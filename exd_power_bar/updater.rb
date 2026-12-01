require 'sketchup.rb'
require 'json'
require 'tmpdir'
require 'net/http'
require 'uri'
require 'openssl'

module EXDPowerBar
  module Updater
    extend self

    GITHUB_RELEASES_URL = 'https://api.github.com/repos/dwiki-a11y/exd-power-bar/releases/latest'.freeze

    @session_checked = false
    @cached_info = nil

    def current_version
      loader = File.expand_path('../exd_power_bar.rb', __dir__)
      if File.exist?(loader)
        txt = File.read(loader, encoding: 'UTF-8')
        return Regexp.last_match(1) if txt =~ /VERSION\s*=\s*['"]([^'"]+)['"]/
      end
      EXDPowerBar::VERSION
    rescue StandardError
      EXDPowerBar::VERSION
    end

    def update_url
      GITHUB_RELEASES_URL
    end

    def normalize_url(raw_url)
      u = raw_url.to_s.strip
      return '' if u.empty?
      return u if u.include?('/releases/download/')

      if u =~ %r{\Ahttps?://github\.com/([^/]+)/([^/]+?)(?:\.git|/releases(?:/latest)?)?/?\z}
        return "https://api.github.com/repos/#{Regexp.last_match(1)}/#{Regexp.last_match(2)}/releases/latest"
      end

      u
    end

    def version_newer?(remote_ver, local_ver)
      r = remote_ver.to_s.sub(/\Av/i, '').split('.').map(&:to_i)
      l = local_ver.to_s.sub(/\Av/i, '').split('.').map(&:to_i)
      len = [r.size, l.size].max
      (0...len).each do |i|
        rv = r[i] || 0
        lv = l[i] || 0
        return true if rv > lv
        return false if rv < lv
      end
      false
    end

    def http_get(url, redirects_left = 5, &block)
      norm = normalize_url(url)
      if norm.empty?
        block.call(false, 'URL sumber update belum diisi.', nil)
        return
      end

      req = Sketchup::Http::Request.new(norm, Sketchup::Http::GET)
      req.headers = {
        'User-Agent' => 'EXDPowerBar-SketchUp',
        'Accept' => 'application/json, application/octet-stream, */*'
      }
      req.start do |_request, response|
        code = response.status_code.to_i
        if (300..399).cover?(code) && redirects_left > 0
          loc = response.headers['Location'] || response.headers['location']
          if loc && !loc.empty?
            http_get(loc, redirects_left - 1, &block)
            next
          end
        end

        if code >= 200 && code < 300
          block.call(true, response.body, response)
        else
          block.call(false, "HTTP #{code} saat mengakses sumber update.", response)
        end
      end
    rescue StandardError => err
      block.call(false, err.message, nil)
    end

    def parse_manifest(body)
      data = JSON.parse(body)

      # Case 1: GitHub Releases API JSON
      if data.is_a?(Hash) && data.key?('tag_name') && data['assets'].is_a?(Array)
        ver = data['tag_name'].to_s.sub(/\Av/i, '')
        rbz_asset = data['assets'].find { |a| a['name'].to_s.downcase.end_with?('.rbz') }
        raise 'Release GitHub tidak memiliki file .rbz.' unless rbz_asset

        return {
          version: ver,
          rbz_url: rbz_asset['browser_download_url'].to_s,
          notes: data['body'].to_s.strip
        }
      end

      # Case 2: Custom version.json (GitHub Raw / Google Drive / Web)
      if data.is_a?(Hash) && data['version'] && data['rbz_url']
        return {
          version: data['version'].to_s.sub(/\Av/i, ''),
          rbz_url: normalize_url(data['rbz_url']),
          notes: data['notes'].to_s.strip
        }
      end

      raise 'Format version.json tidak dikenali.'
    end

    def check_for_update(force: false, &callback)
      url = update_url
      if url.empty?
        callback.call(status: :unconfigured, current: current_version) if callback
        return
      end

      if !force && @session_checked && @cached_info
        callback.call(@cached_info) if callback
        return
      end

      @session_checked = true
      http_get(url) do |ok, body_or_err|
        unless ok
          res = { status: :error, error: body_or_err, current: current_version }
          callback.call(res) if callback
          next
        end

        begin
          manifest = parse_manifest(body_or_err)
          has_new = version_newer?(manifest[:version], current_version)
          res = {
            status: has_new ? :available : :up_to_date,
            current: current_version,
            latest: manifest[:version],
            rbz_url: manifest[:rbz_url],
            notes: manifest[:notes]
          }
          @cached_info = res
          callback.call(res) if callback
        rescue StandardError => err
          callback.call(status: :error, error: err.message, current: current_version) if callback
        end
      end
    end

    def download_binary_file(url, dest_path, redirects_left = 8)
      current_url = url.to_s
      redirects_left.times do
        uri = URI.parse(current_url)
        req = Net::HTTP::Get.new(uri.request_uri)
        req['User-Agent'] = 'EXDPowerBar-SketchUp'
        req['Accept'] = '*/*'
        req['Accept-Encoding'] = 'identity'

        res = Net::HTTP.start(
          uri.host,
          uri.port,
          use_ssl: (uri.scheme == 'https'),
          open_timeout: 15,
          read_timeout: 30
        ) do |http|
          http.request(req)
        end

        if res.is_a?(Net::HTTPRedirection)
          loc = res['location']
          raise 'Redirect tidak memiliki URL tujuan.' unless loc && !loc.empty?

          current_url = URI.join(uri, loc).to_s
          next
        end

        unless res.is_a?(Net::HTTPSuccess)
          raise "HTTP #{res.code} saat mengunduh paket .rbz."
        end

        raw = res.body.to_s.b
        File.binwrite(dest_path, raw)
        if raw.bytesize > 100 && raw.getbyte(0) == 0x50 && raw.getbyte(1) == 0x4B
          return dest_path
        end

        sample = raw.byteslice(0, 24).inspect
        raise "Bukan .rbz valid (HTTP #{res.code}, #{raw.bytesize} bytes, head=#{sample})."
      end

      raise 'Terlalu banyak redirect saat mengunduh .rbz.'
    end

    def download_and_install(rbz_url, &callback)
      norm = rbz_url.to_s.strip
      if norm.empty?
        callback.call(false, 'Link file .rbz tidak valid.') if callback
        return
      end

      UI.start_timer(0.05, false) do
        tmp_rbz = File.join(Dir.tmpdir, "EXD_Power_Bar_update_#{(Time.now.to_f * 1000).to_i}.rbz")
        begin
          download_binary_file(norm, tmp_rbz)
          Sketchup.install_from_archive(tmp_rbz)
          EXDPowerBar.reload
          @cached_info = nil
          new_ver = current_version
          callback.call(true, "EXD Power Bar berhasil diupdate ke v#{new_ver}! Tutup & buka kembali panel.") if callback
        rescue StandardError => err
          callback.call(false, "Gagal update: #{err.message}") if callback
        ensure
          File.delete(tmp_rbz) if File.exist?(tmp_rbz) rescue nil
        end
      end
    end

    def one_click_update(&callback)
      check_for_update(force: true) do |res|
        case res[:status]
        when :available
          if callback
            callback.call(
              stage: :downloading,
              current: res[:current],
              latest: res[:latest],
              message: "Mengunduh & memasang v#{res[:latest]}..."
            )
          end
          download_and_install(res[:rbz_url]) do |ok, msg|
            if callback
              callback.call(
                stage: ok ? :installed : :error,
                ok: ok,
                current: current_version,
                latest: res[:latest],
                message: msg
              )
            end
          end
        when :up_to_date
          if callback
            callback.call(
              stage: :up_to_date,
              current: res[:current],
              latest: res[:latest],
              message: "EXD Power Bar sudah versi terbaru (v#{res[:current]})."
            )
          end
        when :unconfigured
          if callback
            callback.call(
              stage: :unconfigured,
              current: res[:current],
              message: 'Endpoint GitHub Releases belum dikonfigurasi.'
            )
          end
        else
          if callback
            callback.call(
              stage: :error,
              current: res[:current],
              message: res[:error] || 'Gagal mengecek pembaruan.'
            )
          end
        end
      end
    end

    def run_toolbar_update
      Sketchup.status_text = 'EXD Power Bar: Mengecek update...'
      one_click_update do |res|
        case res[:stage]
        when :downloading
          Sketchup.status_text = "EXD Power Bar: #{res[:message]}"
        else
          Sketchup.status_text = res[:message].to_s
          UI.messagebox(res[:message].to_s)
        end
      end
    end
  end
end
