require 'sketchup.rb'

module EXDPowerBar
  module CompositionGuides
    extend self

    PHI = 1.618033988749895

    ASPECT_RATIOS = {
      'viewport'    => 0.0,
      '16:9'        => 16.0 / 9.0,
      '1:1'         => 1.0,
      '4:3'         => 4.0 / 3.0,
      '5:4'         => 5.0 / 4.0,
      '4:5'         => 4.0 / 5.0,
      '3:2'         => 3.0 / 2.0,
      '2:3'         => 2.0 / 3.0,
      '1.618:1'     => PHI,
      '1:1.618'     => 1.0 / PHI,
      '9:16'        => 9.0 / 16.0
    }.freeze

    COLOR_PRESETS = {
      'cyan'   => [56, 189, 248],
      'white'  => [248, 250, 252],
      'yellow' => [250, 204, 21],
      'red'    => [248, 113, 113],
      'green'  => [52, 211, 153]
    }.freeze

    @state = {
      enabled: false,
      aspect: 'viewport',
      apply_camera: false,
      safe_frame_opacity: 55,
      color: 'cyan',
      line_width: 1,
      thirds: true,
      center: false,
      diagonals: false,
      dynamic: false,
      phi: false,
      tri_a: false,
      tri_b: false,
      spiral: false,
      spiral_orient: 0 # 0: TL, 1: TR, 2: BR, 3: BL
    }
    @overlay_by_model = {}
    @overlay_ready = false

    def state
      @state
    end

    def overlay_supported?
      defined?(Sketchup::Overlay) ? true : false
    end

    def overlay_active?
      !!@overlay_ready
    end

    def update_state(opts = {})
      opts.each do |k, v|
        sym = k.to_sym
        next unless @state.key?(sym)

        @state[sym] = v
      end
      @state[:line_width] = @state[:line_width].to_i.clamp(1, 3)
      @state[:safe_frame_opacity] = @state[:safe_frame_opacity].to_i.clamp(0, 90)
      @state[:spiral_orient] = @state[:spiral_orient].to_i % 4
      @state[:aspect] = 'viewport' unless ASPECT_RATIOS.key?(@state[:aspect].to_s)
      @state[:color] = 'cyan' unless COLOR_PRESETS.key?(@state[:color].to_s)

      sync_camera_aspect
      sync_overlay
      model = Sketchup.active_model
      model.active_view.invalidate if model && model.valid?
      @state
    end

    def reset_all
      @state[:enabled] = false
      @state[:aspect] = 'viewport'
      @state[:apply_camera] = false
      @state[:thirds] = false
      @state[:center] = false
      @state[:diagonals] = false
      @state[:dynamic] = false
      @state[:phi] = false
      @state[:tri_a] = false
      @state[:tri_b] = false
      @state[:spiral] = false
      sync_camera_aspect
      sync_overlay
      model = Sketchup.active_model
      model.active_view.invalidate if model && model.valid?
      @state
    end

    def sync_camera_aspect
      model = Sketchup.active_model
      return unless model && model.valid?

      cam = model.active_view.camera
      ratio = ASPECT_RATIOS[@state[:aspect].to_s] || 0.0
      cam.aspect_ratio = (@state[:enabled] && @state[:apply_camera]) ? ratio : 0.0
    rescue StandardError
      nil
    end

    def sync_overlay
      @overlay_ready = false
      return unless overlay_supported?

      model = Sketchup.active_model
      return unless model && model.valid? && model.respond_to?(:overlays)

      ov = @overlay_by_model[model.object_id]
      if ov.nil?
        # Reuse existing overlay if plugin was reloaded in-session
        ov = model.overlays.find { |o| o.respond_to?(:overlay_id) && o.overlay_id == 'exd.composition_guides' }
        if ov.nil?
          ov = GuidesOverlay.new
          model.overlays.add(ov)
        end
        @overlay_by_model[model.object_id] = ov
      end
      ov.enabled = !!@state[:enabled] if ov.respond_to?(:enabled=)
      @overlay_ready = true
    rescue StandardError => err
      @overlay_ready = false
      puts "[EXD Guides] Overlay error: #{err.class}: #{err.message}"
      nil
    end

    def frame_rect(vp_w, vp_h)
      ratio = ASPECT_RATIOS[@state[:aspect].to_s] || 0.0
      return [0.0, 0.0, vp_w.to_f, vp_h.to_f] if ratio <= 0.0 || vp_w <= 1 || vp_h <= 1

      vp_ratio = vp_w.to_f / vp_h.to_f
      if vp_ratio > ratio
        fw = vp_h.to_f * ratio
        x0 = (vp_w.to_f - fw) * 0.5
        [x0, 0.0, x0 + fw, vp_h.to_f]
      else
        fh = vp_w.to_f / ratio
        y0 = (vp_h.to_f - fh) * 0.5
        [0.0, y0, vp_w.to_f, y0 + fh]
      end
    end

    def pt2d(x, y)
      Geom::Point3d.new(x.to_f, y.to_f, 0.0)
    end

    # Foot of perpendicular from point P(px, py) onto line A(ax, ay) -> B(bx, by)
    def perp_foot(px, py, ax, ay, bx, by)
      dx = bx - ax
      dy = by - ay
      len2 = dx * dx + dy * dy
      return [ax, ay] if len2 < 1.0e-9

      t = ((px - ax) * dx + (py - ay) * dy) / len2
      [ax + t * dx, ay + t * dy]
    end

    def build_spiral_points(x0, y0, x1, y1, orient)
      w = x1 - x0
      h = y1 - y0
      return [] if w < 4.0 || h < 4.0

      # Build canonical Fibonacci/Golden spiral in normalized box [0..1] x [0..1]
      # subdividing by golden ratio 7 times
      bx0 = 0.0; by0 = 0.0; bx1 = 1.0; by1 = 1.0
      pts = []
      steps_per_arc = 16

      7.times do |i|
        bw = bx1 - bx0
        bh = by1 - by0
        dir = i % 4
        case dir
        when 0 # left square -> arc from bottom-left to top-right around (bx0+s, by1)
          s = bw / PHI
          cx = bx0 + s; cy = by1
          r_x = s; r_y = bh
          a0 = Math::PI; a1 = 1.5 * Math::PI
          bx0 += s
        when 1 # top square -> arc from top-left to bottom-right around (bx0, by0+s)
          s = bh / PHI
          cx = bx0; cy = by0 + s
          r_x = bw; r_y = s
          a0 = 1.5 * Math::PI; a1 = 2.0 * Math::PI
          by0 += s
        when 2 # right square -> arc from top-right to bottom-left around (bx1-s, by0)
          s = bw / PHI
          cx = bx1 - s; cy = by0
          r_x = s; r_y = bh
          a0 = 0.0; a1 = 0.5 * Math::PI
          bx1 -= s
        else # bottom square -> arc from bottom-right to top-left around (bx1, by1-s)
          s = bh / PHI
          cx = bx1; cy = by1 - s
          r_x = bw; r_y = s
          a0 = 0.5 * Math::PI; a1 = Math::PI
          by1 -= s
        end

        (0..steps_per_arc).each do |k|
          next if i > 0 && k == 0

          ang = a0 + (a1 - a0) * (k.to_f / steps_per_arc)
          nx = cx + r_x * Math.cos(ang)
          ny = cy + r_y * Math.sin(ang)

          # Apply 4-way orientation flip
          fx = (orient == 1 || orient == 2) ? (1.0 - nx) : nx
          fy = (orient == 2 || orient == 3) ? (1.0 - ny) : ny
          pts << pt2d(x0 + fx * w, y0 + fy * h)
        end
      end

      pts
    end

    def draw_guides(view)
      return unless @state[:enabled]

      vp_w = view.vpwidth
      vp_h = view.vpheight
      return if vp_w <= 2 || vp_h <= 2

      x0, y0, x1, y1 = frame_rect(vp_w, vp_h)
      fw = x1 - x0
      fh = y1 - y0
      return if fw < 4.0 || fh < 4.0

      # 1. Safe Frame dark matte bars outside selected aspect ratio
      alpha = (@state[:safe_frame_opacity].to_i * 2.55).round.clamp(0, 235)
      if alpha > 0 && (x0 > 0.5 || y0 > 0.5)
        view.drawing_color = Sketchup::Color.new(10, 13, 20, alpha)
        quads = []
        if x0 > 0.5
          quads.push(pt2d(0, 0), pt2d(x0, 0), pt2d(x0, vp_h), pt2d(0, vp_h))
          quads.push(pt2d(x1, 0), pt2d(vp_w, 0), pt2d(vp_w, vp_h), pt2d(x1, vp_h))
        end
        if y0 > 0.5
          quads.push(pt2d(0, 0), pt2d(vp_w, 0), pt2d(vp_w, y0), pt2d(0, y0))
          quads.push(pt2d(0, y1), pt2d(vp_w, y1), pt2d(vp_w, vp_h), pt2d(0, vp_h))
        end
        view.draw2d(GL_QUADS, quads) unless quads.empty?
      end

      rgb = COLOR_PRESETS[@state[:color].to_s] || [56, 189, 248]
      col_main = Sketchup::Color.new(rgb[0], rgb[1], rgb[2], 215)
      col_sub  = Sketchup::Color.new(rgb[0], rgb[1], rgb[2], 140)
      lw = @state[:line_width].to_i.clamp(1, 3)

      # Safe frame border
      if x0 > 0.5 || y0 > 0.5
        view.drawing_color = col_main
        view.line_width = lw
        view.line_stipple = ''
        view.draw2d(GL_LINE_LOOP, [pt2d(x0, y0), pt2d(x1, y0), pt2d(x1, y1), pt2d(x0, y1)])
      end

      lines = []
      sub_lines = []

      # Rule of Thirds
      if @state[:thirds]
        t1x = x0 + fw / 3.0; t2x = x0 + fw * 2.0 / 3.0
        t1y = y0 + fh / 3.0; t2y = y0 + fh * 2.0 / 3.0
        lines.push(pt2d(t1x, y0), pt2d(t1x, y1), pt2d(t2x, y0), pt2d(t2x, y1))
        lines.push(pt2d(x0, t1y), pt2d(x1, t1y), pt2d(x0, t2y), pt2d(x1, t2y))
      end

      # Center Cross
      if @state[:center]
        mx = x0 + fw * 0.5
        my = y0 + fh * 0.5
        sub_lines.push(pt2d(mx, y0), pt2d(mx, y1), pt2d(x0, my), pt2d(x1, my))
      end

      # Diagonals
      if @state[:diagonals]
        lines.push(pt2d(x0, y0), pt2d(x1, y1), pt2d(x1, y0), pt2d(x0, y1))
      end

      # Dynamic Symmetry (Baroque & Sinister diagonals + 4 reciprocals)
      if @state[:dynamic]
        lines.push(pt2d(x0, y0), pt2d(x1, y1), pt2d(x1, y0), pt2d(x0, y1))
        f1 = perp_foot(x1, y0, x0, y0, x1, y1)
        f2 = perp_foot(x0, y1, x0, y0, x1, y1)
        f3 = perp_foot(x0, y0, x1, y0, x0, y1)
        f4 = perp_foot(x1, y1, x1, y0, x0, y1)
        sub_lines.push(
          pt2d(x1, y0), pt2d(f1[0], f1[1]),
          pt2d(x0, y1), pt2d(f2[0], f2[1]),
          pt2d(x0, y0), pt2d(f3[0], f3[1]),
          pt2d(x1, y1), pt2d(f4[0], f4[1])
        )
      end

      # Golden Ratio Phi Grid (0.382 / 0.618)
      if @state[:phi]
        p1 = 1.0 - (1.0 / PHI)
        p2 = 1.0 / PHI
        gx1 = x0 + fw * p1; gx2 = x0 + fw * p2
        gy1 = y0 + fh * p1; gy2 = y0 + fh * p2
        lines.push(pt2d(gx1, y0), pt2d(gx1, y1), pt2d(gx2, y0), pt2d(gx2, y1))
        lines.push(pt2d(x0, gy1), pt2d(x1, gy1), pt2d(x0, gy2), pt2d(x1, gy2))
      end

      # Golden Triangles A (TL -> BR + perpendiculars)
      if @state[:tri_a]
        f1 = perp_foot(x1, y0, x0, y0, x1, y1)
        f2 = perp_foot(x0, y1, x0, y0, x1, y1)
        lines.push(
          pt2d(x0, y0), pt2d(x1, y1),
          pt2d(x1, y0), pt2d(f1[0], f1[1]),
          pt2d(x0, y1), pt2d(f2[0], f2[1])
        )
      end

      # Golden Triangles B (BL -> TR + perpendiculars)
      if @state[:tri_b]
        f1 = perp_foot(x0, y0, x0, y1, x1, y0)
        f2 = perp_foot(x1, y1, x0, y1, x1, y0)
        lines.push(
          pt2d(x0, y1), pt2d(x1, y0),
          pt2d(x0, y0), pt2d(f1[0], f1[1]),
          pt2d(x1, y1), pt2d(f2[0], f2[1])
        )
      end

      unless sub_lines.empty?
        view.drawing_color = col_sub
        view.line_width = lw
        view.line_stipple = '-'
        view.draw2d(GL_LINES, sub_lines)
      end

      unless lines.empty?
        view.drawing_color = col_main
        view.line_width = lw
        view.line_stipple = ''
        view.draw2d(GL_LINES, lines)
      end

      # Golden Spiral
      if @state[:spiral]
        sp_pts = build_spiral_points(x0, y0, x1, y1, @state[:spiral_orient])
        if sp_pts.size >= 2
          view.drawing_color = col_main
          view.line_width = [lw + 1, 3].min
          view.line_stipple = ''
          view.draw2d(GL_LINE_STRIP, sp_pts)
        end
      end

      # Aspect ratio badge in top-left of safe frame
      if @state[:aspect].to_s != 'viewport'
        view.draw_text(pt2d(x0 + 10, y0 + 10), "EXD Frame · #{@state[:aspect]}", size: 11, color: col_main)
      end
    rescue StandardError
      nil
    end

    def add_named_scene
      model = Sketchup.active_model
      return nil unless model && model.valid?

      default_name = "EXD Scene #{model.pages.size + 1}"
      res = UI.inputbox(['Nama Scene:'], [default_name], 'Simpan Scene Komposisi (EXD)')
      return nil unless res && !res[0].to_s.strip.empty?

      name = res[0].to_s.strip
      model.start_operation('Tambah Scene EXD', true)
      page = model.pages.add(name)
      model.commit_operation
      page ? page.name : name
    rescue StandardError
      nil
    end

    if defined?(Sketchup::Overlay)
      class GuidesOverlay < Sketchup::Overlay
        def initialize
          super('exd.composition_guides', 'EXD Composition Guides',
                description: 'Grid komposisi & safe frame EXD Power Bar')
        end

        def draw(view)
          CompositionGuides.draw_guides(view)
        end
      end
    end
  end
end
