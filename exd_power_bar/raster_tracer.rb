require 'sketchup.rb'

module EXDPowerBar
  module RasterTracer
    extend self

    MAX_GRID_DIM = 180
    MIN_SPEC_AREA = 4.5

    def trace_image(path, threshold: 128, invert: false, smooth_level: 10)
      raise 'File gambar tidak ditemukan.' unless path && File.exist?(path)

      rep = Sketchup::ImageRep.new
      rep.load_file(path)
      img_w = rep.width.to_i
      img_h = rep.height.to_i
      raise 'Gagal membaca ukuran gambar.' if img_w < 2 || img_h < 2

      scale = [MAX_GRID_DIM.to_f / [img_w, img_h].max, 1.0].min
      gw = [(img_w * scale).round, 8].max
      gh = [(img_h * scale).round, 8].max

      lums = Array.new(gh) { Array.new(gw, 0.0) }
      alphas = Array.new(gh) { Array.new(gw, 255.0) }
      min_a = 255.0
      max_a = 0.0

      (0...gh).each do |y|
        v = (y + 0.5) / gh.to_f
        row_l = lums[y]
        row_a = alphas[y]
        (0...gw).each do |x|
          u = (x + 0.5) / gw.to_f
          c = rep.color_at_uv(u, v, true)
          a = c.alpha.to_f
          min_a = a if a < min_a
          max_a = a if a > max_a
          row_a[x] = a
          row_l[x] = 0.299 * c.red + 0.587 * c.green + 0.114 * c.blue
        end
      end

      use_alpha = (min_a < 240.0 && max_a > 20.0)
      thr = threshold.to_f.clamp(5.0, 250.0)

      # Auto-detect background vs foreground polarity using 4 corners when opaque
      if use_alpha
        fg_bright = true
      else
        corner_avg = (lums[0][0] + lums[0][gw - 1] + lums[gh - 1][0] + lums[gh - 1][gw - 1]) * 0.25
        fg_bright = corner_avg <= 128.0
      end
      fg_bright = !fg_bright if invert

      # Pad with 1px background border (-100) so all contours strictly close
      pw = gw + 2
      ph = gh + 2
      field = Array.new(ph) { Array.new(pw, -100.0) }

      (0...gh).each do |y|
        src = use_alpha ? alphas[y] : lums[y]
        dst = field[y + 1]
        (0...gw).each do |x|
          val = src[x]
          dst[x + 1] = fg_bright ? (val - thr) : (thr - val)
        end
      end

      loops = marching_squares_loops(field, pw, ph)
      raise 'Tidak ada bentuk/kontras yang terdeteksi. Coba ubah Ambang Warna atau centang Balik Warna.' if loops.empty?

      px_to_mm = (25.4 / 96.0) * (img_w.to_f / gw.to_f)
      eps = smooth_level.to_i <= 6 ? 0.45 : (smooth_level.to_i >= 15 ? 0.72 : 0.58)
      passes = smooth_level.to_i >= 16 ? 2 : (smooth_level.to_i >= 7 ? 1 : 0)

      raw_paths = []
      loops.each do |loop_pts|
        next if loop_pts.size < 3
        next if poly_area(loop_pts).abs < MIN_SPEC_AREA

        simp = rdp_closed(loop_pts, eps)
        next if simp.size < 3

        smoothed = simp
        passes.times { smoothed = chaikin_closed_preserve_corners(smoothed) }
        next if smoothed.size < 3

        # Shift from padded coords (1..gw+1) back to (0..gw)
        shifted = smoothed.map { |px, py| [px - 1.0, py - 1.0] }
        raw_paths << { pts: shifted, closed: true, filled: true, stroked: false, stroke_w: 1.0 }
      end

      raise 'Bentuk terlalu kecil setelah penyaringan noise. Coba ubah Ambang Warna.' if raw_paths.empty?

      norm = VectorGeometry.normalize_vector_paths(raw_paths, px_to_mm, flip_y: false)
      norm.merge(
        pages: 1,
        is_raster: true,
        raster_threshold: thr.round,
        raster_invert: !!invert
      )
    end

    def interp(a, b)
      d = b - a
      d.abs < 1.0e-9 ? 0.5 : (-a / d).clamp(0.01, 0.99)
    end

    def marching_squares_loops(field, pw, ph)
      edge_pts = {}
      adj = Hash.new { |h, k| h[k] = [] }

      (0...(ph - 1)).each do |cy|
        row0 = field[cy]
        row1 = field[cy + 1]
        (0...(pw - 1)).each do |cx|
          v0 = row0[cx]
          v1 = row0[cx + 1]
          v2 = row1[cx + 1]
          v3 = row1[cx]

          idx = (v0 > 0.0 ? 1 : 0) |
                (v1 > 0.0 ? 2 : 0) |
                (v2 > 0.0 ? 4 : 0) |
                (v3 > 0.0 ? 8 : 0)
          next if idx == 0 || idx == 15

          segs = case idx
                 when 1, 14 then [[3, 0]]
                 when 2, 13 then [[0, 1]]
                 when 3, 12 then [[3, 1]]
                 when 4, 11 then [[1, 2]]
                 when 6, 9  then [[0, 2]]
                 when 7, 8  then [[2, 3]]
                 when 5
                   ((v0 + v1 + v2 + v3) * 0.25) > 0.0 ? [[3, 2], [0, 1]] : [[3, 0], [1, 2]]
                 when 10
                   ((v0 + v1 + v2 + v3) * 0.25) > 0.0 ? [[0, 3], [1, 2]] : [[0, 1], [2, 3]]
                 else
                   []
                 end

          segs.each do |e_a, e_b|
            ka = edge_key(cx, cy, e_a)
            kb = edge_key(cx, cy, e_b)
            edge_pts[ka] ||= edge_point(cx, cy, e_a, v0, v1, v2, v3)
            edge_pts[kb] ||= edge_point(cx, cy, e_b, v0, v1, v2, v3)
            adj[ka] << kb
            adj[kb] << ka
          end
        end
      end

      visited = {}
      loops = []

      adj.each_key do |start_k|
        next if visited[start_k]

        loop_keys = []
        curr = start_k
        prev = nil
        safety = edge_pts.size + 4

        while curr && safety > 0
          safety -= 1
          visited[curr] = true
          loop_keys << curr
          neighbors = adj[curr]
          nxt = neighbors.find { |nk| nk != prev && !visited[nk] }
          break unless nxt

          prev = curr
          curr = nxt
        end

        loops << loop_keys.map { |k| edge_pts[k] } if loop_keys.size >= 3
      end

      loops
    end

    def edge_key(cx, cy, edge_id)
      case edge_id
      when 0 then [:h, cx, cy]
      when 1 then [:v, cx + 1, cy]
      when 2 then [:h, cx, cy + 1]
      else        [:v, cx, cy]
      end
    end

    def edge_point(cx, cy, edge_id, v0, v1, v2, v3)
      case edge_id
      when 0 then [cx + interp(v0, v1), cy.to_f]
      when 1 then [(cx + 1).to_f, cy + interp(v1, v2)]
      when 2 then [cx + interp(v3, v2), (cy + 1).to_f]
      else        [cx.to_f, cy + interp(v0, v3)]
      end
    end

    def poly_area(pts)
      area = 0.0
      n = pts.size
      (0...n).each do |i|
        x1, y1 = pts[i]
        x2, y2 = pts[(i + 1) % n]
        area += (x1 * y2 - x2 * y1)
      end
      area * 0.5
    end

    def point_seg_dist(px, py, ax, ay, bx, by)
      dx = bx - ax
      dy = by - ay
      len2 = dx * dx + dy * dy
      return Math.hypot(px - ax, py - ay) if len2 < 1.0e-12

      t = ((px - ax) * dx + (py - ay) * dy) / len2
      t = t.clamp(0.0, 1.0)
      Math.hypot(px - (ax + t * dx), py - (ay + t * dy))
    end

    def rdp_open(pts, eps)
      return pts if pts.size <= 2

      ax, ay = pts.first
      bx, by = pts.last
      max_d = -1.0
      max_i = 0
      (1...(pts.size - 1)).each do |i|
        d = point_seg_dist(pts[i][0], pts[i][1], ax, ay, bx, by)
        if d > max_d
          max_d = d
          max_i = i
        end
      end

      if max_d > eps
        left = rdp_open(pts[0..max_i], eps)
        right = rdp_open(pts[max_i..-1], eps)
        left[0...-1] + right
      else
        [pts.first, pts.last]
      end
    end

    def rdp_closed(pts, eps)
      return pts if pts.size <= 4

      # Split closed ring at point farthest from index 0
      p0 = pts[0]
      far_i = 1
      far_d = -1.0
      (1...pts.size).each do |i|
        d = (pts[i][0] - p0[0])**2 + (pts[i][1] - p0[1])**2
        if d > far_d
          far_d = d
          far_i = i
        end
      end

      s1 = rdp_open(pts[0..far_i], eps)
      s2 = rdp_open(pts[far_i..-1] + [pts[0]], eps)
      merged = s1[0...-1] + s2[0...-1]
      merged.size >= 3 ? merged : pts
    end

    def chaikin_closed_preserve_corners(pts)
      n = pts.size
      return pts if n < 3

      sharp = Array.new(n, false)
      (0...n).each do |i|
        a = pts[(i - 1) % n]
        b = pts[i]
        c = pts[(i + 1) % n]
        v1x = b[0] - a[0]; v1y = b[1] - a[1]
        v2x = c[0] - b[0]; v2y = c[1] - b[1]
        l1 = Math.hypot(v1x, v1y)
        l2 = Math.hypot(v2x, v2y)
        next if l1 < 1.0e-6 || l2 < 1.0e-6

        dot = (v1x * v2x + v1y * v2y) / (l1 * l2)
        # Keep angles sharper than ~55 degrees intact
        sharp[i] = dot < 0.57
      end

      out = []
      (0...n).each do |i|
        p0 = pts[i]
        p1 = pts[(i + 1) % n]
        if sharp[i] && sharp[(i + 1) % n]
          out << p0
        elsif sharp[i]
          out << p0
          out << [0.25 * p0[0] + 0.75 * p1[0], 0.25 * p0[1] + 0.75 * p1[1]]
        elsif sharp[(i + 1) % n]
          out << [0.75 * p0[0] + 0.25 * p1[0], 0.75 * p0[1] + 0.25 * p1[1]]
        else
          out << [0.75 * p0[0] + 0.25 * p1[0], 0.75 * p0[1] + 0.25 * p1[1]]
          out << [0.25 * p0[0] + 0.75 * p1[0], 0.25 * p0[1] + 0.75 * p1[1]]
        end
      end
      out
    end
  end
end
