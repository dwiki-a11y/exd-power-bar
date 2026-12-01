require 'sketchup.rb'
require 'rexml/document'
require 'zlib'
require 'json'
require 'tmpdir'
require 'fileutils'
require_relative 'raster_tracer'

module EXDPowerBar
  module VectorGeometry
    extend self

    DICT_ENTITY = 'DantaVector3D'.freeze
    DICT_STORE  = 'DantaVector3Ds'.freeze
    MIN_SEG     = 0.002 # inches (~0.05 mm)
    PX_TO_MM    = 25.4 / 96.0
    PT_TO_MM    = 25.4 / 72.0

    # --- 2D Affine Matrix helpers [a, b, c, d, e, f] ---
    def mat_identity
      [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]
    end

    def mat_mul(m1, m2)
      a1, b1, c1, d1, e1, f1 = m1
      a2, b2, c2, d2, e2, f2 = m2
      [
        a1 * a2 + c1 * b2,
        b1 * a2 + d1 * b2,
        a1 * c2 + c1 * d2,
        b1 * c2 + d1 * d2,
        a1 * e2 + c1 * f2 + e1,
        b1 * e2 + d1 * f2 + f1
      ]
    end

    def mat_apply(m, x, y)
      [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]]
    end

    def parse_transform(str)
      return mat_identity if str.nil? || str.strip.empty?

      m = mat_identity
      str.scan(/([a-zA-Z]+)\s*\(([^)]*)\)/) do |fn, args_str|
        args = args_str.scan(/[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?/).map(&:to_f)
        t = case fn.downcase
            when 'matrix'
              args.size >= 6 ? args[0, 6] : mat_identity
            when 'translate'
              [1.0, 0.0, 0.0, 1.0, args[0] || 0.0, args[1] || 0.0]
            when 'scale'
              sx = args[0] || 1.0
              sy = args[1] || sx
              [sx, 0.0, 0.0, sy, 0.0, 0.0]
            when 'rotate'
              rad = (args[0] || 0.0) * Math::PI / 180.0
              cs = Math.cos(rad)
              sn = Math.sin(rad)
              rot = [cs, sn, -sn, cs, 0.0, 0.0]
              if args.size >= 3
                cx, cy = args[1], args[2]
                mat_mul([1.0, 0.0, 0.0, 1.0, cx, cy], mat_mul(rot, [1.0, 0.0, 0.0, 1.0, -cx, -cy]))
              else
                rot
              end
            when 'skewx'
              rad = (args[0] || 0.0) * Math::PI / 180.0
              [1.0, 0.0, Math.tan(rad), 1.0, 0.0, 0.0]
            when 'skewy'
              rad = (args[0] || 0.0) * Math::PI / 180.0
              [1.0, Math.tan(rad), 0.0, 1.0, 0.0, 0.0]
            else
              mat_identity
            end
        m = mat_mul(m, t)
      end
      m
    end

    # --- SVG Unit Parsing ---
    def parse_svg_length_mm(str)
      return nil if str.nil? || str.strip.empty?
      return nil unless str.strip =~ /\A([-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?)\s*(mm|cm|m|in|pt|pc|px)?\z/i

      val = Regexp.last_match(1).to_f
      unit = (Regexp.last_match(2) || 'px').downcase
      case unit
      when 'mm' then val
      when 'cm' then val * 10.0
      when 'm'  then val * 1000.0
      when 'in' then val * 25.4
      when 'pt' then val * PT_TO_MM
      when 'pc' then val * PT_TO_MM * 12.0
      else val * PX_TO_MM
      end
    end

    # --- Curve Tessellation ---
    def sample_cubic(p0, p1, p2, p3, segs)
      (1..segs).map do |i|
        t = i.to_f / segs
        u = 1.0 - t
        u2 = u * u
        t2 = t * t
        [
          u2 * u * p0[0] + 3 * u2 * t * p1[0] + 3 * u * t2 * p2[0] + t2 * t * p3[0],
          u2 * u * p0[1] + 3 * u2 * t * p1[1] + 3 * u * t2 * p2[1] + t2 * t * p3[1]
        ]
      end
    end

    def sample_quad(p0, p1, p2, segs)
      (1..segs).map do |i|
        t = i.to_f / segs
        u = 1.0 - t
        [
          u * u * p0[0] + 2 * u * t * p1[0] + t * t * p2[0],
          u * u * p0[1] + 2 * u * t * p1[1] + t * t * p2[1]
        ]
      end
    end

    def sample_arc(p0, rx, ry, x_rot_deg, large_arc, sweep, p1, segs)
      x0, y0 = p0
      x1, y1 = p1
      return [p1] if (x0 - x1).abs < 1.0e-9 && (y0 - y1).abs < 1.0e-9
      return [p1] if rx.abs < 1.0e-9 || ry.abs < 1.0e-9

      rx = rx.abs
      ry = ry.abs
      phi = x_rot_deg * Math::PI / 180.0
      cos_phi = Math.cos(phi)
      sin_phi = Math.sin(phi)

      dx2 = (x0 - x1) / 2.0
      dy2 = (y0 - y1) / 2.0
      x1p = cos_phi * dx2 + sin_phi * dy2
      y1p = -sin_phi * dx2 + cos_phi * dy2

      lambda_sq = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
      if lambda_sq > 1.0
        lam = Math.sqrt(lambda_sq)
        rx *= lam
        ry *= lam
      end

      rx2 = rx * rx
      ry2 = ry * ry
      x1p2 = x1p * x1p
      y1p2 = y1p * y1p

      num = [0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2].max
      den = rx2 * y1p2 + ry2 * x1p2
      factor = den > 1.0e-12 ? Math.sqrt(num / den) : 0.0
      factor = -factor if large_arc == sweep

      cxp = factor * (rx * y1p / ry)
      cyp = factor * (-ry * x1p / rx)

      cx = cos_phi * cxp - sin_phi * cyp + (x0 + x1) / 2.0
      cy = sin_phi * cxp + cos_phi * cyp + (y0 + y1) / 2.0

      vec_ang = lambda do |ux, uy, vx, vy|
        dot = ux * vx + uy * vy
        len = Math.sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
        return 0.0 if len < 1.0e-12

        ang = Math.acos([[dot / len, -1.0].max, 1.0].min)
        (ux * vy - uy * vx) < 0 ? -ang : ang
      end

      theta1 = vec_ang.call(1.0, 0.0, (x1p - cxp) / rx, (y1p - cyp) / ry)
      dtheta = vec_ang.call((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
      dtheta -= 2.0 * Math::PI if !sweep && dtheta > 0
      dtheta += 2.0 * Math::PI if sweep && dtheta < 0

      steps = [(segs * (dtheta.abs / (Math::PI / 2.0))).ceil, 2].max
      (1..steps).map do |i|
        th = theta1 + dtheta * i.to_f / steps
        xr = rx * Math.cos(th)
        yr = ry * Math.sin(th)
        [
          cos_phi * xr - sin_phi * yr + cx,
          sin_phi * xr + cos_phi * yr + cy
        ]
      end
    end

    NUM_RE = /\G[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?/

    # --- SVG Path Tokenizer (handles compact A-command flags like 01 without spaces) ---
    def tokenize_svg_path(d)
      tokens = []
      i = 0
      len = d.length
      cmd = nil
      param_idx = 0

      while i < len
        ch = d[i]
        if ch =~ /[\s,]/
          i += 1
        elsif ch =~ /[a-zA-Z]/
          cmd = ch
          param_idx = 0
          tokens << ch
          i += 1
        elsif (cmd == 'A' || cmd == 'a') && (param_idx % 7 == 3 || param_idx % 7 == 4)
          if ch == '0' || ch == '1'
            tokens << ch.to_f
            param_idx += 1
          end
          i += 1
        else
          m = NUM_RE.match(d, i)
          if m && !m[0].empty?
            tokens << m[0].to_f
            param_idx += 1
            i += m[0].length
          else
            i += 1
          end
        end
      end
      tokens
    end

    def parse_path_d(d, curve_segs)
      tokens = tokenize_svg_path(d.to_s)
      subpaths = []
      curr_pts = []
      cx = 0.0
      cy = 0.0
      sx = 0.0
      sy = 0.0
      last_cp = nil
      last_cmd = nil
      i = 0

      flush = lambda do |closed|
        if curr_pts.size >= 2
          subpaths << { pts: curr_pts, closed: closed }
        end
        curr_pts = []
      end

      next_num = lambda do
        val = tokens[i]
        i += 1
        val.is_a?(Numeric) ? val.to_f : 0.0
      end

      while i < tokens.size
        tok = tokens[i]
        if tok.is_a?(String)
          cmd = tok
          i += 1
        end

        case cmd
        when 'M', 'm'
          flush.call(false)
          nx = next_num.call + (cmd == 'm' ? cx : 0.0)
          ny = next_num.call + (cmd == 'm' ? cy : 0.0)
          cx = sx = nx
          cy = sy = ny
          curr_pts = [[cx, cy]]
          last_cp = nil
          last_cmd = cmd
          cmd = cmd == 'm' ? 'l' : 'L'
        when 'L', 'l'
          nx = next_num.call + (cmd == 'l' ? cx : 0.0)
          ny = next_num.call + (cmd == 'l' ? cy : 0.0)
          cx = nx; cy = ny
          curr_pts << [cx, cy]
          last_cp = nil
          last_cmd = cmd
        when 'H', 'h'
          nx = next_num.call + (cmd == 'h' ? cx : 0.0)
          cx = nx
          curr_pts << [cx, cy]
          last_cp = nil
          last_cmd = cmd
        when 'V', 'v'
          ny = next_num.call + (cmd == 'v' ? cy : 0.0)
          cy = ny
          curr_pts << [cx, cy]
          last_cp = nil
          last_cmd = cmd
        when 'C', 'c'
          rel = cmd == 'c'
          x1 = next_num.call + (rel ? cx : 0.0)
          y1 = next_num.call + (rel ? cy : 0.0)
          x2 = next_num.call + (rel ? cx : 0.0)
          y2 = next_num.call + (rel ? cy : 0.0)
          x3 = next_num.call + (rel ? cx : 0.0)
          y3 = next_num.call + (rel ? cy : 0.0)
          curr_pts.concat(sample_cubic([cx, cy], [x1, y1], [x2, y2], [x3, y3], curve_segs))
          last_cp = [x2, y2]
          cx = x3; cy = y3
          last_cmd = cmd
        when 'S', 's'
          rel = cmd == 's'
          if %w[C c S s].include?(last_cmd) && last_cp
            x1 = 2.0 * cx - last_cp[0]
            y1 = 2.0 * cy - last_cp[1]
          else
            x1 = cx; y1 = cy
          end
          x2 = next_num.call + (rel ? cx : 0.0)
          y2 = next_num.call + (rel ? cy : 0.0)
          x3 = next_num.call + (rel ? cx : 0.0)
          y3 = next_num.call + (rel ? cy : 0.0)
          curr_pts.concat(sample_cubic([cx, cy], [x1, y1], [x2, y2], [x3, y3], curve_segs))
          last_cp = [x2, y2]
          cx = x3; cy = y3
          last_cmd = cmd
        when 'Q', 'q'
          rel = cmd == 'q'
          x1 = next_num.call + (rel ? cx : 0.0)
          y1 = next_num.call + (rel ? cy : 0.0)
          x2 = next_num.call + (rel ? cx : 0.0)
          y2 = next_num.call + (rel ? cy : 0.0)
          curr_pts.concat(sample_quad([cx, cy], [x1, y1], [x2, y2], curve_segs))
          last_cp = [x1, y1]
          cx = x2; cy = y2
          last_cmd = cmd
        when 'T', 't'
          rel = cmd == 't'
          if %w[Q q T t].include?(last_cmd) && last_cp
            x1 = 2.0 * cx - last_cp[0]
            y1 = 2.0 * cy - last_cp[1]
          else
            x1 = cx; y1 = cy
          end
          x2 = next_num.call + (rel ? cx : 0.0)
          y2 = next_num.call + (rel ? cy : 0.0)
          curr_pts.concat(sample_quad([cx, cy], [x1, y1], [x2, y2], curve_segs))
          last_cp = [x1, y1]
          cx = x2; cy = y2
          last_cmd = cmd
        when 'A', 'a'
          rel = cmd == 'a'
          rx = next_num.call
          ry = next_num.call
          rot = next_num.call
          laf = next_num.call != 0.0
          swf = next_num.call != 0.0
          x1 = next_num.call + (rel ? cx : 0.0)
          y1 = next_num.call + (rel ? cy : 0.0)
          curr_pts.concat(sample_arc([cx, cy], rx, ry, rot, laf, swf, [x1, y1], curve_segs))
          cx = x1; cy = y1
          last_cp = nil
          last_cmd = cmd
        when 'Z', 'z'
          cx = sx; cy = sy
          flush.call(true)
          last_cp = nil
          last_cmd = cmd
        else
          i += 1
        end
      end
      flush.call(false)
      subpaths
    end

    def extract_style_prop(el, prop)
      st = el.attributes['style'].to_s
      if st =~ /(?:^|;)\s*#{Regexp.escape(prop)}\s*:\s*([^;]+)/i
        return Regexp.last_match(1).strip
      end
      el.attributes[prop]
    end

    def parse_svg_string(svg_text, curve_segs = 12)
      doc = REXML::Document.new(svg_text)
      root = doc.root
      raise 'File SVG tidak valid (tidak memiliki elemen root).' unless root

      defs = {}
      root.elements.each('.//*[@id]') do |el|
        defs[el.attributes['id']] = el
      end

      vb = root.attributes['viewBox']
      vb_nums = vb ? vb.strip.split(/[\s,]+/).map(&:to_f) : nil
      w_mm = parse_svg_length_mm(root.attributes['width'])
      h_mm = parse_svg_length_mm(root.attributes['height'])

      unit_scale_mm = if w_mm && vb_nums && vb_nums.size == 4 && vb_nums[2] > 0
                        w_mm / vb_nums[2]
                      elsif h_mm && vb_nums && vb_nums.size == 4 && vb_nums[3] > 0
                        h_mm / vb_nums[3]
                      else
                        PX_TO_MM
                      end

      raw_paths = []

      walk = lambda do |el, ctm, in_defs|
        name = el.name.downcase
        return if name == 'defs' && !in_defs
        return if name == 'clippath' || name == 'mask' || name == 'pattern' || name == 'lineargradient' || name == 'radialgradient'

        disp = extract_style_prop(el, 'display')
        vis = extract_style_prop(el, 'visibility')
        return if disp == 'none' || vis == 'hidden'

        local_m = parse_transform(el.attributes['transform'])
        next_m = mat_mul(ctm, local_m)

        fill_val = extract_style_prop(el, 'fill')
        stroke_val = extract_style_prop(el, 'stroke')
        sw_val = extract_style_prop(el, 'stroke-width')
        stroke_w = sw_val ? sw_val.to_f : 1.0
        has_fill = fill_val.nil? || (fill_val != 'none' && fill_val != 'transparent')
        has_stroke = stroke_val && stroke_val != 'none' && stroke_val != 'transparent'

        emit_subpaths = lambda do |subs|
          subs.each do |sp|
            tpts = sp[:pts].map { |pt| mat_apply(next_m, pt[0], pt[1]) }
            next if tpts.size < 2

            raw_paths << {
              pts: tpts,
              closed: sp[:closed],
              filled: has_fill && sp[:closed],
              stroked: !!has_stroke,
              stroke_w: stroke_w
            }
          end
        end

        case name
        when 'path'
          d = el.attributes['d']
          emit_subpaths.call(parse_path_d(d, curve_segs)) if d && !d.empty?
        when 'rect'
          x = (el.attributes['x'] || 0).to_f
          y = (el.attributes['y'] || 0).to_f
          w = (el.attributes['width'] || 0).to_f
          h = (el.attributes['height'] || 0).to_f
          rx = (el.attributes['rx'] || el.attributes['ry'] || 0).to_f.abs
          ry = (el.attributes['ry'] || el.attributes['rx'] || 0).to_f.abs
          if w > 0 && h > 0
            rx = [rx, w / 2.0].min
            ry = [ry, h / 2.0].min
            if rx > 1.0e-5 && ry > 1.0e-5
              d = format('M%f %f H%f A%f %f 0 0 1 %f %f V%f A%f %f 0 0 1 %f %f H%f A%f %f 0 0 1 %f %f V%f A%f %f 0 0 1 %f %f Z',
                         x + rx, y, x + w - rx, rx, ry, x + w, y + ry, y + h - ry, rx, ry, x + w - rx, y + h,
                         x + rx, rx, ry, x, y + h - ry, y + ry, rx, ry, x + rx, y)
              emit_subpaths.call(parse_path_d(d, curve_segs))
            else
              emit_subpaths.call([{ pts: [[x, y], [x + w, y], [x + w, y + h], [x, y + h]], closed: true }])
            end
          end
        when 'circle'
          cx = (el.attributes['cx'] || 0).to_f
          cy = (el.attributes['cy'] || 0).to_f
          r  = (el.attributes['r'] || 0).to_f.abs
          if r > 0
            segs = [curve_segs * 4, 16].max
            pts = (0...segs).map do |k|
              a = 2.0 * Math::PI * k / segs
              [cx + r * Math.cos(a), cy + r * Math.sin(a)]
            end
            emit_subpaths.call([{ pts: pts, closed: true }])
          end
        when 'ellipse'
          cx = (el.attributes['cx'] || 0).to_f
          cy = (el.attributes['cy'] || 0).to_f
          rx = (el.attributes['rx'] || 0).to_f.abs
          ry = (el.attributes['ry'] || 0).to_f.abs
          if rx > 0 && ry > 0
            segs = [curve_segs * 4, 16].max
            pts = (0...segs).map do |k|
              a = 2.0 * Math::PI * k / segs
              [cx + rx * Math.cos(a), cy + ry * Math.sin(a)]
            end
            emit_subpaths.call([{ pts: pts, closed: true }])
          end
        when 'line'
          x1 = (el.attributes['x1'] || 0).to_f
          y1 = (el.attributes['y1'] || 0).to_f
          x2 = (el.attributes['x2'] || 0).to_f
          y2 = (el.attributes['y2'] || 0).to_f
          emit_subpaths.call([{ pts: [[x1, y1], [x2, y2]], closed: false }])
        when 'polyline', 'polygon'
          nums = el.attributes['points'].to_s.scan(/[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?/).map(&:to_f)
          pts = nums.each_slice(2).select { |pair| pair.size == 2 }
          emit_subpaths.call([{ pts: pts, closed: name == 'polygon' }]) if pts.size >= 2
        when 'use'
          href = el.attributes['xlink:href'] || el.attributes['href']
          if href && href.start_with?('#')
            target = defs[href[1..-1]]
            if target
              ux = (el.attributes['x'] || 0).to_f
              uy = (el.attributes['y'] || 0).to_f
              use_m = mat_mul(next_m, [1.0, 0.0, 0.0, 1.0, ux, uy])
              walk.call(target, use_m, true)
            end
          end
        else
          el.elements.each { |child| walk.call(child, next_m, in_defs) }
        end
      end

      walk.call(root, mat_identity, false)
      normalize_vector_paths(raw_paths, unit_scale_mm, flip_y: true)
    end

    # --- PDF / Adobe AI conversion via pdftocairo + Ruby fallback ---
    def find_poppler_bin(name)
      plugins = Sketchup.find_support_file('Plugins')
      return nil unless plugins

      cand = File.join(plugins, 'PDFImport', 'bin', name)
      File.exist?(cand) ? cand : nil
    end

    def run_hidden(cmd_args)
      cmd_str = cmd_args.map { |a| a.include?(' ') ? "\"#{a}\"" : a }.join(' ')
      if RUBY_PLATFORM =~ /mswin|mingw|cygwin/i
        begin
          require 'win32ole'
          shell = WIN32OLE.new('WScript.Shell')
          rc = shell.Run(cmd_str, 0, true)
          return rc == 0
        rescue StandardError
          return system(*cmd_args)
        end
      else
        system(*cmd_args)
      end
    end

    def pdf_page_count(path)
      pdfinfo = find_poppler_bin('pdfinfo.exe')
      return 1 unless pdfinfo

      tmp_out = File.join(Dir.tmpdir, "dwiki_info_#{(Time.now.to_f * 1000).to_i}.txt")
      if RUBY_PLATFORM =~ /mswin|mingw|cygwin/i
        begin
          require 'win32ole'
          shell = WIN32OLE.new('WScript.Shell')
          shell.Run("cmd /c \"\"#{pdfinfo}\" \"#{path}\" > \"#{tmp_out}\"\"", 0, true)
          if File.exist?(tmp_out)
            txt = File.read(tmp_out, encoding: 'BINARY')
            File.delete(tmp_out) rescue nil
            return Regexp.last_match(1).to_i if txt =~ /^Pages:\s+(\d+)/i
          end
        rescue StandardError
          return 1
        end
      end
      1
    end

    def parse_pdf_or_ai(path, page = 1, curve_segs = 12)
      pdftocairo = find_poppler_bin('pdftocairo.exe')
      if pdftocairo
        tmp_svg = File.join(Dir.tmpdir, "dwiki_vec_#{(Time.now.to_f * 1000).to_i}_#{rand(10_000)}.svg")
        begin
          ok = run_hidden([pdftocairo, '-svg', '-f', page.to_s, '-l', page.to_s, path, tmp_svg])
          if ok && File.exist?(tmp_svg) && File.size(tmp_svg) > 50
            svg_txt = File.read(tmp_svg, encoding: 'UTF-8')
            res = parse_svg_string(svg_txt, curve_segs)
            return res unless res[:paths].empty?
          end
        ensure
          File.delete(tmp_svg) if File.exist?(tmp_svg) rescue nil
        end
      end

      # Pure-Ruby fallback for legacy PostScript .ai or simple uncompressed/FlateDecode PDFs
      parse_pdf_ai_stream_fallback(path, curve_segs)
    end

    def parse_pdf_ai_stream_fallback(path, curve_segs)
      raw = File.binread(path)
      chunks = []
      raw.scan(/stream\r?\n(.*?)\r?\n?endstream/m) do |m|
        s = m[0]
        begin
          chunks << Zlib::Inflate.inflate(s)
        rescue StandardError
          chunks << s
        end
      end
      chunks << raw if chunks.empty?

      raw_paths = []
      chunks.each do |chunk|
        next unless chunk =~ /\s[mlc]\s|\sre\s/m

        ctm_stack = [mat_identity]
        curr_pts = []
        cx = 0.0; cy = 0.0
        nums = []

        flush_ps = lambda do |closed, filled, stroked|
          if curr_pts.size >= 2
            m = ctm_stack.last
            tpts = curr_pts.map { |pt| mat_apply(m, pt[0], pt[1]) }
            raw_paths << { pts: tpts, closed: closed, filled: filled && closed, stroked: stroked, stroke_w: 1.0 }
          end
          curr_pts = []
        end

        chunk.scan(/[-+]?(?:\d*\.\d+|\d+\.?)|[a-zA-Z\*']+/) do |tok|
          if tok =~ /\A[-+]?(?:\d*\.\d+|\d+\.?)\z/
            nums << tok.to_f
          else
            case tok
            when 'q'
              ctm_stack << ctm_stack.last.dup
              nums.clear
            when 'Q'
              ctm_stack.pop if ctm_stack.size > 1
              nums.clear
            when 'cm'
              if nums.size >= 6
                ctm_stack[-1] = mat_mul(ctm_stack[-1], nums[-6, 6])
              end
              nums.clear
            when 'm'
              if nums.size >= 2
                flush_ps.call(false, false, false)
                cx, cy = nums[-2], nums[-1]
                curr_pts = [[cx, cy]]
              end
              nums.clear
            when 'l', 'L'
              if nums.size >= 2
                cx, cy = nums[-2], nums[-1]
                curr_pts << [cx, cy]
              end
              nums.clear
            when 'c', 'C'
              if nums.size >= 6
                x1, y1, x2, y2, x3, y3 = nums[-6, 6]
                curr_pts.concat(sample_cubic([cx, cy], [x1, y1], [x2, y2], [x3, y3], curve_segs))
                cx = x3; cy = y3
              end
              nums.clear
            when 'v', 'V'
              if nums.size >= 4
                x2, y2, x3, y3 = nums[-4, 4]
                curr_pts.concat(sample_cubic([cx, cy], [cx, cy], [x2, y2], [x3, y3], curve_segs))
                cx = x3; cy = y3
              end
              nums.clear
            when 'y', 'Y'
              if nums.size >= 4
                x1, y1, x3, y3 = nums[-4, 4]
                curr_pts.concat(sample_cubic([cx, cy], [x1, y1], [x3, y3], [x3, y3], curve_segs))
                cx = x3; cy = y3
              end
              nums.clear
            when 're'
              if nums.size >= 4
                flush_ps.call(false, false, false)
                rx, ry, rw, rh = nums[-4, 4]
                m = ctm_stack.last
                tpts = [[rx, ry], [rx + rw, ry], [rx + rw, ry + rh], [rx, ry + rh]].map { |pt| mat_apply(m, pt[0], pt[1]) }
                raw_paths << { pts: tpts, closed: true, filled: true, stroked: false, stroke_w: 1.0 }
              end
              nums.clear
            when 'h'
              flush_ps.call(true, false, false)
              nums.clear
            when 'S', 's'
              flush_ps.call(tok == 's', false, true)
              nums.clear
            when 'f', 'F', 'f*'
              flush_ps.call(true, true, false)
              nums.clear
            when 'B', 'b', 'B*', 'b*'
              flush_ps.call(tok == 'b' || tok == 'b*', true, true)
              nums.clear
            when 'n', 'W', 'W*'
              curr_pts.clear
              nums.clear
            else
              nums.clear
            end
          end
        end
      end

      normalize_vector_paths(raw_paths, PT_TO_MM, flip_y: false)
    end

    def load_file(path, page = 1, curve_segs = 12, threshold: 128, invert: false)
      raise 'File tidak ditemukan.' unless path && File.exist?(path)

      ext = File.extname(path).downcase
      res = case ext
            when '.svg'
              svg_txt = File.read(path, encoding: 'UTF-8')
              res_svg = parse_svg_string(svg_txt, curve_segs)
              res_svg[:pages] = 1
              res_svg
            when '.pdf', '.ai'
              pages = pdf_page_count(path)
              p_num = page.to_i.clamp(1, [pages, 1].max)
              res_pdf = parse_pdf_or_ai(path, p_num, curve_segs)
              res_pdf[:pages] = pages
              res_pdf
            when '.png', '.jpg', '.jpeg', '.bmp'
              RasterTracer.trace_image(path, threshold: threshold, invert: invert, smooth_level: curve_segs)
            else
              raise 'Format tidak didukung. Pilih file .svg, .pdf, .ai, .png, atau .jpg.'
            end

      raise 'Tidak ada garis/vektor yang ditemukan di file ini.' if res[:paths].empty?

      res[:path] = path
      res[:ext] = ext
      res[:page] = page.to_i
      res[:curve_segs] = curve_segs
      res
    end

    def normalize_vector_paths(raw_paths, unit_scale_mm, flip_y: true)
      cleaned = []
      min_x = Float::INFINITY; min_y = Float::INFINITY
      max_x = -Float::INFINITY; max_y = -Float::INFINITY

      raw_paths.each do |rp|
        pts = rp[:pts].map do |x, y|
          px = x * unit_scale_mm
          py = (flip_y ? -y : y) * unit_scale_mm
          [px, py]
        end

        dedup = []
        pts.each do |pt|
          if dedup.empty? || Math.hypot(pt[0] - dedup.last[0], pt[1] - dedup.last[1]) > 1.0e-4
            dedup << pt
          end
        end
        closed = rp[:closed]
        if dedup.size >= 3 && Math.hypot(dedup.first[0] - dedup.last[0], dedup.first[1] - dedup.last[1]) < 0.05
          dedup.pop
          closed = true
        end
        next if dedup.size < 2 || (closed && dedup.size < 3)

        dedup.each do |px, py|
          min_x = px if px < min_x
          min_y = py if py < min_y
          max_x = px if px > max_x
          max_y = py if py > max_y
        end

        cleaned << {
          pts: dedup,
          closed: closed,
          filled: rp[:filled],
          stroked: rp[:stroked],
          stroke_w_mm: (rp[:stroke_w] || 1.0) * unit_scale_mm
        }
      end

      return { paths: [], width_mm: 0.0, height_mm: 0.0 } if cleaned.empty?

      w_mm = max_x - min_x
      h_mm = max_y - min_y
      shifted = cleaned.map do |cp|
        cp.merge(pts: cp[:pts].map { |x, y| [x - min_x, y - min_y] })
      end

      { paths: shifted, width_mm: w_mm, height_mm: h_mm }
    end

    # --- 2D Geometry Utilities (Hole Detection + Stroke Ribbon) ---
    def point_in_poly?(px, py, poly)
      inside = false
      n = poly.size
      j = n - 1
      (0...n).each do |i|
        xi, yi = poly[i]
        xj, yj = poly[j]
        if ((yi > py) != (yj > py)) && (px < (xj - xi) * (py - yi) / (yj - yi + 1.0e-15) + xi)
          inside = !inside
        end
        j = i
      end
      inside
    end

    def poly_area(poly)
      area = 0.0
      n = poly.size
      (0...n).each do |i|
        x1, y1 = poly[i]
        x2, y2 = poly[(i + 1) % n]
        area += (x1 * y2 - x2 * y1)
      end
      area * 0.5
    end

    def build_stroke_ribbon(pts, closed, half_w)
      return [] if pts.size < 2 || half_w <= 1.0e-5

      n = pts.size
      dirs = []
      seg_count = closed ? n : n - 1
      (0...seg_count).each do |i|
        p0 = pts[i]
        p1 = pts[(i + 1) % n]
        dx = p1[0] - p0[0]
        dy = p1[1] - p0[1]
        len = Math.hypot(dx, dy)
        dirs << (len > 1.0e-9 ? [dx / len, dy / len] : [1.0, 0.0])
      end

      left_pts = []
      right_pts = []

      (0...n).each do |i|
        if !closed && i == 0
          nx, ny = -dirs[0][1], dirs[0][0]
          left_pts << [pts[0][0] + nx * half_w, pts[0][1] + ny * half_w]
          right_pts << [pts[0][0] - nx * half_w, pts[0][1] - ny * half_w]
        elsif !closed && i == n - 1
          nx, ny = -dirs[-1][1], dirs[-1][0]
          left_pts << [pts[-1][0] + nx * half_w, pts[-1][1] + ny * half_w]
          right_pts << [pts[-1][0] - nx * half_w, pts[-1][1] - ny * half_w]
        else
          d0 = dirs[(i - 1) % seg_count]
          d1 = dirs[i % seg_count]
          n0 = [-d0[1], d0[0]]
          n1 = [-d1[1], d1[0]]
          mx = n0[0] + n1[0]
          my = n0[1] + n1[1]
          mlen = Math.hypot(mx, my)
          if mlen < 1.0e-5
            left_pts << [pts[i][0] + n1[0] * half_w, pts[i][1] + n1[1] * half_w]
            right_pts << [pts[i][0] - n1[0] * half_w, pts[i][1] - n1[1] * half_w]
          else
            mx /= mlen; my /= mlen
            dot = mx * n1[0] + my * n1[1]
            miter = dot.abs > 0.25 ? [half_w / dot, half_w * 2.5].min : half_w * 2.0
            left_pts << [pts[i][0] + mx * miter, pts[i][1] + my * miter]
            right_pts << [pts[i][0] - mx * miter, pts[i][1] - my * miter]
          end
        end
      end

      if closed
        [left_pts, right_pts.reverse]
      else
        [left_pts + right_pts.reverse]
      end
    end

    # --- Build 3D Group inside SketchUp ---
    def store_record(owner, record)
      owner.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(owner, vec_id)
      raw = owner.get_attribute(DICT_STORE, vec_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def find_vector_at(entity)
      return nil unless entity && entity.valid?

      vec_id = entity.get_attribute(DICT_ENTITY, 'vec_id')
      return nil unless vec_id.is_a?(String) && !vec_id.empty?

      active = Sketchup.active_model.active_entities
      rec = fetch_record(active.parent, vec_id)
      return nil unless rec

      { vec_id: vec_id, record: rec, group: entity }
    end

    def scaled_polylines(parsed, target_width_inch, mode_3d, stroke_w_inch)
      w_mm = parsed[:width_mm]
      return [] if w_mm <= 1.0e-6

      scale_in = target_width_inch.to_f / w_mm
      paths = parsed[:paths]

      if mode_3d == 'stroke_3d'
        half_w = [stroke_w_inch.to_f * 0.5, MIN_SEG].max
        polys = []
        paths.each do |p|
          scaled_pts = p[:pts].map { |x, y| [x * scale_in, y * scale_in] }
          ribbons = build_stroke_ribbon(scaled_pts, p[:closed], half_w)
          ribbons.each { |rb| polys << { pts: rb, closed: true } if rb.size >= 3 }
        end
        polys
      else
        paths.map do |p|
          { pts: p[:pts].map { |x, y| [x * scale_in, y * scale_in] }, closed: p[:closed] }
        end
      end
    end

    def largest_mesh_triangle_centroid(mesh)
      best_tri = nil
      best_area = -1.0
      (1..mesh.count_polygons).each do |idx|
        tri = mesh.polygon_points_at(idx)
        next unless tri && tri.size >= 3

        ax = tri[1].x - tri[0].x
        ay = tri[1].y - tri[0].y
        bx = tri[2].x - tri[0].x
        by = tri[2].y - tri[0].y
        area = (ax * by - ay * bx).abs
        if area > best_area
          best_area = area
          best_tri = tri
        end
      end
      return nil unless best_tri

      [
        (best_tri[0].x + best_tri[1].x + best_tri[2].x) / 3.0,
        (best_tri[0].y + best_tri[1].y + best_tri[2].y) / 3.0
      ]
    end

    def build_group(entities, parsed, target_width_inch, extrude_inch, stroke_w_inch, mode_3d, existing_vec_id: nil, existing_group: nil)
      raise 'Tidak ada path vektor yang dapat dibuat.' if parsed[:paths].empty?

      vec_id = existing_vec_id || "dv_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"
      mode = mode_3d.to_s
      polys = scaled_polylines(parsed, target_width_inch, mode, stroke_w_inch)
      raise 'Geometri hasil skala terlalu kecil.' if polys.empty?

      if existing_group && existing_group.valid?
        grp = existing_group
        grp.entities.clear!
      else
        grp = entities.add_group
        base_name = File.basename(parsed[:path].to_s, '.*')
        grp.name = base_name.empty? ? 'EXD Vector 3D' : "Vector: #{base_name}"
      end

      g_ents = grp.entities

      if mode == 'lines_2d'
        polys.each do |pl|
          pts3d = pl[:pts].map { |x, y| Geom::Point3d.new(x, y, 0.0) }
          pts3d << pts3d.first if pl[:closed]
          edges = []
          (0...(pts3d.size - 1)).each do |i|
            next if pts3d[i].distance(pts3d[i + 1]) < 0.001

            ed = g_ents.add_line(pts3d[i], pts3d[i + 1])
            edges << ed if ed
          end
          g_ents.weld(edges) if edges.size > 1 && g_ents.respond_to?(:weld)
        end
      else
        closed_polys = polys.select { |pl| pl[:closed] && pl[:pts].size >= 3 }.map { |pl| pl[:pts] }
        open_polys   = polys.reject { |pl| pl[:closed] }

        # If file only has open strokes and user picked Extrude Solid, auto-convert open strokes to thin ribbons!
        if closed_polys.empty? && !open_polys.empty?
          half_w = [stroke_w_inch.to_f * 0.5, MIN_SEG].max
          open_polys.each do |pl|
            build_stroke_ribbon(pl[:pts], false, half_w).each do |rb|
              closed_polys << rb if rb.size >= 3
            end
          end
          open_polys = []
        end

        all_edges = []
        closed_polys.each do |poly|
          pts3d = poly.map { |x, y| Geom::Point3d.new(x, y, 0.0) }
          (0...pts3d.size).each do |i|
            p0 = pts3d[i]
            p1 = pts3d[(i + 1) % pts3d.size]
            next if p0.distance(p1) < 0.001

            ed = g_ents.add_line(p0, p1)
            all_edges << ed if ed
          end
        end

        all_edges.each { |ed| ed.find_faces if ed.valid? }

        # Even-odd hole detection: remove faces inside odd nesting depth (holes like O, A, B, etc.)
        if mode != 'stroke_3d' && closed_polys.size > 1
          faces_to_erase = []
          g_ents.grep(Sketchup::Face).each do |f|
            next unless f.valid?

            mesh = f.mesh
            next if mesh.count_polygons < 1

            c = largest_mesh_triangle_centroid(mesh)
            next unless c

            crossings = closed_polys.count { |poly| point_in_poly?(c[0], c[1], poly) }
            faces_to_erase << f if crossings.even?
          end
          g_ents.erase_entities(faces_to_erase) unless faces_to_erase.empty?
        elsif mode == 'stroke_3d' && closed_polys.size > 1
          # For stroke_3d, keep faces whose centroid lies inside at least one ribbon polygon
          faces_to_erase = []
          g_ents.grep(Sketchup::Face).each do |f|
            next unless f.valid?

            mesh = f.mesh
            next if mesh.count_polygons < 1

            c = largest_mesh_triangle_centroid(mesh)
            next unless c

            inside_any = closed_polys.any? { |poly| point_in_poly?(c[0], c[1], poly) }
            faces_to_erase << f unless inside_any
          end
          g_ents.erase_entities(faces_to_erase) unless faces_to_erase.empty?
        end

        # Also add any leftover open line art if present
        open_polys.each do |pl|
          pts3d = pl[:pts].map { |x, y| Geom::Point3d.new(x, y, 0.0) }
          (0...(pts3d.size - 1)).each do |i|
            next if pts3d[i].distance(pts3d[i + 1]) < 0.001

            g_ents.add_line(pts3d[i], pts3d[i + 1])
          end
        end

        # Extrude faces to 3D
        if (mode == 'extrude' || mode == 'stroke_3d') && extrude_inch.to_f.abs >= MIN_SEG
          h = extrude_inch.to_f
          faces = g_ents.grep(Sketchup::Face).select(&:valid?)
          faces.each do |f|
            next unless f.valid?

            f.reverse! if f.normal.z < 0
            f.pushpull(h)
          end

          # Smooth vertical side edges along curve bends
          g_ents.grep(Sketchup::Edge).each do |ed|
            next unless ed.valid? && ed.faces.size == 2
            next unless (ed.start.position.z - ed.end.position.z).abs > MIN_SEG

            f0, f1 = ed.faces
            if f0.normal.angle_between(f1.normal) < 0.75
              ed.soft = true
              ed.smooth = true
              ed.casts_shadows = true
            end
          end
        end
      end

      grp.set_attribute(DICT_ENTITY, 'vec_id', vec_id)
      store_record(entities.parent, {
        'id' => vec_id,
        'path' => parsed[:path],
        'page' => parsed[:page],
        'curve_segs' => parsed[:curve_segs],
        'target_width' => target_width_inch.to_f,
        'extrude' => extrude_inch.to_f,
        'stroke_w' => stroke_w_inch.to_f,
        'mode_3d' => mode,
        'raster_threshold' => parsed[:raster_threshold],
        'raster_invert' => !!parsed[:raster_invert]
      })

      grp
    end
  end
end
