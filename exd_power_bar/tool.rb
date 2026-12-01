require 'sketchup.rb'
require 'json'
require 'tmpdir'
require 'fileutils'

module EXDPowerBar
  class Tool
    UNIT_TO_INCH = {
      'mm'   => 1.0 / 25.4,
      'cm'   => 1.0 / 2.54,
      'm'    => 1.0 / 0.0254,
      'inch' => 1.0
    }.freeze

    def initialize(initial_tab = 'round')
      @model = Sketchup.active_model
      @unit = detect_unit(@model)
      @tab = %w[round bevel jpp vector bend dim guides].include?(initial_tab.to_s) ? initial_tab.to_s : 'round'

      # Bend (TrueBend-style) state
      @bend_angle = 90.0
      @bend_segments = 16
      @bend_plane = 'xy'
      @bend_target = nil
      @bend_plan = nil
      @bend_edit_id = nil

      # Dimensi (Auto-Dimensioning) state
      @dim_mode = 'total'
      @dim_view = 'front'
      @dim_step = (@unit == 'm' ? 0.01 : 1.0)
      @dim_whole_obj = true
      @dim_offset_inch = 150.0 * UNIT_TO_INCH['mm']
      @dim_show_x = true
      @dim_show_y = true
      @dim_show_z = true
      @dim_placement = 'bottom'
      @dim_flip_side = false
      @dim_show_suffix = false
      @dim_targets = []
      @dim_edges = []
      @dim_plan = nil
      @dim_edit_id = nil
      @dim_edit_group = nil

      # Round / Bevel state
      @radius_inch = 10.0 * UNIT_TO_INCH['mm']
      @segments = @tab == 'bevel' ? 8 : 12
      @style = 'fillet'
      @pick_mode = 'loop'

      # JPP state
      @jpp_dist_inch = 20.0 * UNIT_TO_INCH['mm']
      @jpp_mode = 'joint'
      @jpp_finishing = 'thicken'
      @jpp_borders = 'contour'
      @jpp_vec_axis = 'auto'
      @jpp_make_group = false
      @jpp_surface_mode = true

      # Vector 3D (SVG/PDF/AI) state
      @vec_path = nil
      @vec_parsed = nil
      @vec_page = 1
      @vec_curve_segs = 10
      @vec_width_inch = 200.0 * UNIT_TO_INCH['mm']
      @vec_extrude_inch = 20.0 * UNIT_TO_INCH['mm']
      @vec_stroke_inch = 4.0 * UNIT_TO_INCH['mm']
      @vec_mode_3d = 'extrude'
      @vec_threshold = 128
      @vec_invert = false
      @vec_origin = Geom::Point3d.new(0, 0, 0)
      @vec_edit_id = nil
      @vec_edit_group = nil

      @mode = :pick # :pick | :create | :edit
      @round_targets = []
      @round_edit_ids = []

      @bevel_edges = []
      @bevel_plan = nil
      @bevel_edit_ids = []

      @jpp_faces = []
      @jpp_plan = nil
      @jpp_edit_ids = []

      @hover = nil
      @hint = nil
      @dialog = nil
      @dialog_ready = false
      @coalesce_key = nil
      @closing_dialog = false
      @op_started = false
    end

    def detect_unit(model)
      case model.options['UnitsOptions']['LengthUnit']
      when 0, 1 then 'inch'
      when 3 then 'cm'
      when 4 then 'm'
      else 'mm'
      end
    end

    def to_unit(inches, unit = @unit)
      inches.to_f / UNIT_TO_INCH.fetch(unit, UNIT_TO_INCH['mm'])
    end

    def to_inch(val, unit = @unit)
      val.to_f * UNIT_TO_INCH.fetch(unit, UNIT_TO_INCH['mm'])
    end

    def activate
      prev_model = @model
      @model = Sketchup.active_model
      @tool_active = true
      @unit = detect_unit(@model) unless dialog_open?
      @hover = nil
      @hint = nil
      @coalesce_key = nil
      clear_targets if prev_model && prev_model != @model && dialog_open?
      load_from_selection unless @skip_next_sel_load
      @skip_next_sel_load = false
      open_dialog
      update_status_text
      @model.active_view.invalidate
    end

    # Panel tetap terbuka (standby) saat user pindah ke Select Tool / tool lain.
    # Panel hanya ditutup lewat tombol X pada jendela panel.
    def deactivate(view)
      @tool_active = false
      @hover = nil
      show_dialog_message('Panel standby — pilih objek dengan Select Tool, lalu klik tombol/tab di panel untuk melanjutkan.', false) if dialog_open?
      view.invalidate if view
    end

    def dialog_open?
      !!(@dialog && @dialog.visible?)
    rescue StandardError
      false
    end

    def tool_active?
      !!@tool_active
    end

    # Dipanggil sebelum setiap aksi dari panel: aktifkan kembali EXD Tool
    # (dan baca ulang selection hanya jika memang dibutuhkan).
    def ensure_tool_active(reload_sel: true)
      return if @tool_active

      model = Sketchup.active_model
      return unless model

      @skip_next_sel_load = !reload_sel
      model.select_tool(self)
    end

    def add_cb(dialog, name, &blk)
      passive = %w[ready install_update one_click_update].include?(name)
      no_reload = %w[set_tab restore clear update_guides reset_guides add_guides_scene set_pick_mode set_jpp_options set_dim_whole_obj dim_auto_offset clear_all_dims add_dim_scene].include?(name)
      dialog.add_action_callback(name) do |ctx, *args|
        ensure_tool_active(reload_sel: !no_reload && @mode == :pick) unless passive
        blk.call(ctx, *args)
      end
    end

    def resume(view)
      update_status_text
      view.invalidate
    end

    def onCancel(_reason, view)
      if @mode != :pick
        clear_targets
        view.invalidate
      else
        @model.select_tool(nil)
      end
    end

    def load_from_selection
      sel = @model.selection.to_a
      active = @model.active_entities
      return if sel.empty?

      # Scope modular edit detection to the active tab so objects made by JPP / Vector / Round / Bevel
      # can still be freely processed by other tabs (e.g. Bevel or Round on a JPP object, or Bend on a Vector 3D group).
      if @tab == 'vector'
        sel.each do |ent|
          next unless ent.valid? && active.include?(ent)

          hit = VectorGeometry.find_vector_at(ent)
          if hit
            enter_vector_edit(hit[:vec_id], hit[:group])
            return
          end
        end
        return
      end

      return if @tab == 'guides'

      if @tab == 'dim'
        sel.each do |ent|
          next unless ent.valid? && active.include?(ent)

          hit = DimGeometry.find_dim_at(ent)
          if hit
            enter_dim_edit(hit[:dim_id], hit[:group])
            return
          end
        end

        valid_sel = sel.select { |e| e.valid? && active.include?(e) }
        if !valid_sel.empty?
          if valid_sel.all? { |e| e.is_a?(Sketchup::Edge) }
            @dim_mode = 'edges'
            set_dim_edges(valid_sel)
          else
            set_dim_bounds(valid_sel)
          end
        end
        return
      end

      if @tab == 'bend'
        sel.each do |ent|
          next unless ent.valid? && active.include?(ent)

          hit = BendGeometry.find_bend_at(ent)
          if hit
            enter_bend_edit(hit[:bend_id], hit[:entity])
            return
          end
        end

        container = sel.find do |ent|
          ent.valid? && active.include?(ent) &&
            (ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance))
        end
        set_bend_target(container) if container
        return
      end

      if @tab == 'round'
        r_ids = sel.map do |ent|
          next nil unless ent.valid? && active.include?(ent)

          hit = RoundGeometry.find_curve_at(ent)
          hit ? hit[:curve_id] : nil
        end.compact.uniq
        unless r_ids.empty?
          enter_round_edit(r_ids)
          return
        end
      elsif @tab == 'bevel'
        active_sel = sel.select { |ent| ent.valid? && active.include?(ent) }
        b_hits = active_sel.map { |ent| BevelGeometry.find_bevel_at(ent) }
        if !active_sel.empty? && b_hits.all?
          b_ids = b_hits.map { |h| h[:bevel_id] }.uniq
          enter_bevel_edit(b_ids)
          return
        end
      elsif @tab == 'jpp'
        j_ids = sel.map do |ent|
          next nil unless ent.valid? && active.include?(ent)

          hit = JppGeometry.find_jpp_at(ent)
          hit ? hit[:jpp_id] : nil
        end.compact.uniq
        unless j_ids.empty?
          enter_jpp_edit(j_ids)
          return
        end
      end

      # Raw Edges or Faces selected (works even on geometry previously created by JPP / Round / Bevel)
      edges = sel.grep(Sketchup::Edge).select { |ed| ed.valid? && active.include?(ed) }
      faces = sel.grep(Sketchup::Face).select { |f| f.valid? && active.include?(f) }

      if !faces.empty?
        if @tab == 'jpp' || faces.size > 1
          @tab = 'jpp'
          set_jpp_faces(faces)
          return
        elsif edges.empty?
          @tab = 'bevel'
          b_edges = faces.flat_map { |f| f.outer_loop.edges }.uniq
          set_bevel_edges(b_edges, auto_radius: true)
          return
        end
      end

      return if edges.empty?

      if edges.size > 1
        plan = BevelGeometry.analyze_selection(edges)
        if plan
          @tab = 'bevel'
          set_bevel_edges(edges, auto_radius: true)
          return
        end
      end

      if @tab == 'bevel'
        set_bevel_edges(edges, auto_radius: true)
      else
        load_round_from_edges(edges)
      end
    end

    def load_round_from_edges(edges)
      targets = []
      edges.each do |ed|
        info = RoundGeometry.analyze_edge_3d(ed)
        targets << info if info
      end
      if targets.empty? && edges.size >= 2
        checked = {}
        edges.each do |ed|
          [ed.start, ed.end].each do |v|
            next if checked[v.object_id]
            checked[v.object_id] = true
            next unless (v.edges - edges).empty? || (v.edges & edges).size == 2

            info = RoundGeometry.analyze_corner_2d(v)
            targets << info if info
          end
        end
      end

      if !targets.empty?
        enter_round_create(targets, auto_radius: true)
      else
        @hint = 'Edge yang dipilih bukan sudut 3D antar 2 bidang (atau grup belum dibuka).'
        sync_dialog
      end
    end

    def switch_tab(new_tab)
      new_tab = %w[round bevel jpp vector bend dim guides].include?(new_tab.to_s) ? new_tab.to_s : 'round'
      return if new_tab == @tab

      carry_edges = if @mode == :create
                      if @tab == 'round'
                        @round_targets.map { |t| t[:kind] == :edge_3d && t[:edge].valid? ? t[:edge] : nil }.compact
                      elsif @tab == 'bevel'
                        @bevel_edges.select(&:valid?)
                      else
                        []
                      end
                    else
                      []
                    end

      carry_faces = if @mode == :create
                      if @tab == 'jpp'
                        @jpp_faces.select(&:valid?)
                      elsif @tab == 'bevel' && !@bevel_edges.empty?
                        common = @bevel_edges.select(&:valid?).map(&:faces).reduce(:&)
                        common ? common.select(&:valid?) : []
                      else
                        []
                      end
                    else
                      []
                    end

      @tab = new_tab
      EXDPowerBar.last_tab = @tab
      @segments = @tab == 'bevel' ? [@segments, 32].min : @segments
      @hover = nil
      @hint = nil
      @coalesce_key = nil

      reset_all_targets

      if @tab == 'round' && !carry_edges.empty?
        load_round_from_edges(carry_edges)
      elsif @tab == 'bevel' && !carry_edges.empty?
        set_bevel_edges(carry_edges, auto_radius: true)
      elsif @tab == 'bevel' && !carry_faces.empty?
        set_bevel_edges(carry_faces.flat_map { |f| f.outer_loop.edges }.uniq, auto_radius: true)
      elsif @tab == 'jpp' && !carry_faces.empty?
        set_jpp_faces(carry_faces)
      elsif @tab == 'vector' && @vec_parsed
        @mode = :create
        sync_dialog
      elsif @tab == 'bend'
        active = @model.active_entities
        container = @model.selection.find do |ent|
          ent.valid? && active.include?(ent) &&
            (ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance))
        end
        if container
          ex_bend = BendGeometry.find_bend_at(container)
          ex_bend ? enter_bend_edit(ex_bend[:bend_id], ex_bend[:entity]) : set_bend_target(container)
        else
          sync_dialog
        end
      elsif @tab == 'dim'
        active = @model.active_entities
        valid_sel = @model.selection.select { |e| e.valid? && active.include?(e) }
        if !valid_sel.empty?
          hit = valid_sel.map { |e| DimGeometry.find_dim_at(e) }.compact.first
          if hit
            enter_dim_edit(hit[:dim_id], hit[:group])
          elsif valid_sel.all? { |e| e.is_a?(Sketchup::Edge) }
            @dim_mode = 'edges'
            set_dim_edges(valid_sel)
          else
            set_dim_bounds(valid_sel)
          end
        else
          sync_dialog
        end
      else
        sync_dialog
      end

      update_status_text
      @model.active_view.invalidate
    end

    def reset_all_targets
      @mode = :pick
      @round_targets = []
      @round_edit_ids = []
      @bevel_edges = []
      @bevel_plan = nil
      @bevel_edit_ids = []
      @jpp_faces = []
      @jpp_plan = nil
      @jpp_edit_ids = []
      @vec_edit_id = nil
      @vec_edit_group = nil
      @bend_target = nil
      @bend_plan = nil
      @bend_edit_id = nil
      @dim_targets = []
      @dim_edges = []
      @dim_plan = nil
      @dim_edit_id = nil
      @dim_edit_group = nil
    end

    def enter_round_create(targets, auto_radius: false)
      reset_all_targets
      @tab = 'round'
      @mode = :create
      @round_targets = targets
      @coalesce_key = nil
      @hint = nil

      max_r = round_max_radius
      if auto_radius && max_r && (@radius_inch <= RoundGeometry::MIN_CHORD || @radius_inch > max_r * 0.85)
        @radius_inch = [max_r * 0.25, to_inch(10.0, 'mm')].min
      elsif max_r && @radius_inch > max_r
        @radius_inch = max_r * 0.5
      end

      sync_dialog
      update_status_text
    end

    def enter_round_edit(curve_ids)
      reset_all_targets
      @tab = 'round'
      @mode = :edit
      @round_edit_ids = curve_ids.uniq
      @hint = nil

      rec = RoundGeometry.fetch_record(@model.active_entities, @round_edit_ids.first)
      if rec
        @radius_inch = rec['radius'].to_f
        @segments = rec['segments'].to_i
        @style = rec['style'].to_s
      end

      sync_dialog
      update_status_text
    end

    def set_bevel_edges(edges, auto_radius: false)
      raw_valid = edges.uniq.select(&:valid?)
      edges = raw_valid.select { |ed| !BevelGeometry.flat_edge?(ed) }
      if edges.empty?
        clear_targets
        if !raw_valid.empty? && raw_valid.all? { |ed| ed.faces.size < 2 }
          @hint = 'Edge ini hanya menempel pada 1 bidang (sisi terbuka/bolong). Tutup dulu bidangnya agar bisa di-Bevel 3D.'
        elsif !raw_valid.empty?
          @hint = 'Edge ini datar atau tidak membentuk sudut antar 2 bidang.'
        end
        sync_dialog
        update_status_text
        return
      end

      plan = BevelGeometry.analyze_selection(edges)
      if plan
        reset_all_targets
        @tab = 'bevel'
        @mode = :create
        @bevel_edges = plan[:edges]
        @bevel_plan = plan
        @coalesce_key = nil
        @hint = nil

        if auto_radius && (@radius_inch <= BevelGeometry::MIN_CHORD || @radius_inch > plan[:max_radius] * 0.85)
          @radius_inch = [plan[:max_radius] * 0.25, to_inch(5.0, 'mm')].min
        elsif @radius_inch > plan[:max_radius]
          @radius_inch = plan[:max_radius] * 0.5
        end
        @segments = @segments.clamp(2, 32)
      else
        @hint = 'Pilihan edge tidak valid untuk Bevel (pastikan membatasi 2 bidang & maksimal sudut 3-arah).'
      end

      sync_dialog
      update_status_text
    end

    def enter_bevel_edit(bevel_ids)
      reset_all_targets
      @tab = 'bevel'
      @mode = :edit
      @bevel_edit_ids = bevel_ids.uniq
      @hint = nil

      rec = BevelGeometry.fetch_record(@model.active_entities, @bevel_edit_ids.first)
      if rec
        @radius_inch = rec['radius'].to_f
        @segments = rec['segments'].to_i.clamp(2, 32)
        @style = rec['style'].to_s
      end

      sync_dialog
      update_status_text
    end

    def set_jpp_faces(faces)
      faces = faces.uniq.select(&:valid?)
      if faces.empty?
        clear_targets
        return
      end

      plan = JppGeometry.analyze_faces(faces)
      if plan
        reset_all_targets
        @tab = 'jpp'
        @mode = :create
        @jpp_faces = plan[:faces]
        @jpp_plan = plan
        @coalesce_key = nil
        @hint = nil
      else
        @hint = 'Pilih minimal 1 face yang valid.'
      end

      sync_dialog
      update_status_text
    end

    def enter_jpp_edit(jpp_ids)
      reset_all_targets
      @tab = 'jpp'
      @mode = :edit
      @jpp_edit_ids = jpp_ids.uniq
      @hint = nil

      rec = JppGeometry.fetch_record(@model.active_entities.parent, @jpp_edit_ids.first)
      if rec
        @jpp_dist_inch = rec['dist'].to_f
        @jpp_mode = rec['jpp_mode'].to_s
        @jpp_finishing = rec['finishing'].to_s
        @jpp_borders = rec['borders'].to_s
        @jpp_vec_axis = rec['vec_axis'].to_s
        @jpp_make_group = !!rec['make_group']
      end

      sync_dialog
      update_status_text
    end

    def enter_vector_edit(vec_id, group)
      reset_all_targets
      @tab = 'vector'
      @mode = :edit
      @vec_edit_id = vec_id
      @vec_edit_group = group
      @hint = nil

      rec = VectorGeometry.fetch_record(@model.active_entities.parent, vec_id)
      if rec
        @vec_path = rec['path']
        @vec_page = (rec['page'] || 1).to_i
        @vec_curve_segs = (rec['curve_segs'] || 10).to_i
        @vec_width_inch = rec['target_width'].to_f
        @vec_extrude_inch = rec['extrude'].to_f
        @vec_stroke_inch = rec['stroke_w'].to_f
        @vec_mode_3d = rec['mode_3d'].to_s
        @vec_threshold = (rec['raster_threshold'] || 128).to_i
        @vec_invert = !!rec['raster_invert']
        if @vec_path && File.exist?(@vec_path)
          @vec_parsed = VectorGeometry.load_file(@vec_path, @vec_page, @vec_curve_segs, threshold: @vec_threshold, invert: @vec_invert) rescue nil
        end
      end

      sync_dialog
      update_status_text
    end

    def set_bend_target(ent)
      plan = BendGeometry.analyze_container(ent)
      if plan
        reset_all_targets
        @tab = 'bend'
        @mode = :create
        @bend_target = ent
        @bend_plan = plan
        @coalesce_key = nil
        @hint = nil
      else
        @hint = 'Group/Component ini tidak memiliki geometri yang dapat dibengkokkan.'
      end

      sync_dialog
      update_status_text
    end

    def enter_bend_edit(bend_id, entity)
      reset_all_targets
      @tab = 'bend'
      @mode = :edit
      @bend_edit_id = bend_id
      @bend_target = entity
      @bend_plan = BendGeometry.analyze_container(entity)
      @hint = nil

      rec = BendGeometry.fetch_record(@model.active_entities.parent, bend_id)
      if rec
        @bend_angle = rec['angle'].to_f
        @bend_segments = rec['segments'].to_i.clamp(2, 48)
        @bend_plane = rec['bend_plane'].to_s if %w[xy xz yx yz].include?(rec['bend_plane'].to_s)
      end

      sync_dialog
      update_status_text
    end

    def set_dim_bounds(ents)
      raw = ents.uniq.select(&:valid?)
      if @dim_whole_obj && raw.size == 1 && raw.first.is_a?(Sketchup::Face)
        conn = raw.first.all_connected.select { |e| e.valid? && (e.is_a?(Sketchup::Face) || e.is_a?(Sketchup::Edge)) }
        raw = conn unless conn.empty?
      end
      valid = raw
      if valid.empty?
        clear_targets
        return
      end

      plan = DimGeometry.analyze_bounds_entities(valid)
      if plan
        reset_all_targets
        @tab = 'dim'
        @mode = :create
        @dim_targets = valid
        @dim_plan = plan
        @dim_offset_inch = DimGeometry.recommended_offset_inch(plan)
        @coalesce_key = nil
        @hint = nil
      else
        @hint = 'Objek tidak memiliki ukuran bounding box yang valid.'
      end

      sync_dialog
      update_status_text
    end

    def set_dim_edges(edges)
      valid = edges.grep(Sketchup::Edge).uniq.select(&:valid?)
      if valid.empty?
        clear_targets
        return
      end

      plan = DimGeometry.analyze_edges(valid)
      if plan
        reset_all_targets
        @tab = 'dim'
        @mode = :create
        @dim_edges = valid
        @dim_plan = plan
        @coalesce_key = nil
        @hint = nil
      else
        @hint = 'Pilih minimal 1 garis edge yang valid.'
      end

      sync_dialog
      update_status_text
    end

    def enter_dim_edit(dim_id, group)
      reset_all_targets
      @tab = 'dim'
      @mode = :edit
      @dim_edit_id = dim_id
      @dim_edit_group = group
      @hint = nil

      rec = DimGeometry.fetch_record(@model.active_entities.parent, dim_id)
      if rec
        @dim_offset_inch = rec['offset'].to_f if rec['offset'].to_f > 0
        @dim_show_x = rec.key?('show_x') ? !!rec['show_x'] : true
        @dim_show_y = rec.key?('show_y') ? !!rec['show_y'] : true
        @dim_show_z = rec.key?('show_z') ? !!rec['show_z'] : true
        @dim_placement = rec['placement'].to_s == 'top' ? 'top' : 'bottom'
        @dim_mode = %w[total chain edges].include?(rec['dim_mode'].to_s) ? rec['dim_mode'].to_s : 'total'
        @dim_view = %w[front side top 3d].include?(rec['dim_view'].to_s) ? rec['dim_view'].to_s : 'front'
        @dim_flip_side = !!rec['flip_side']
        @dim_show_suffix = rec.key?('show_suffix') ? !!rec['show_suffix'] : false
        @unit = rec['unit'].to_s if UNIT_TO_INCH.key?(rec['unit'].to_s)
        @dim_step = rec['dim_step'].to_f > 0 ? rec['dim_step'].to_f : (@unit == 'm' ? 0.01 : 1.0)
        @dim_plan = DimGeometry.plan_from_record(rec)
      end

      sync_dialog
      update_status_text
    end

    def pick_vector_file
      filter = 'Semua Format (*.svg;*.pdf;*.ai;*.png;*.jpg;*.jpeg;*.bmp)|*.svg;*.pdf;*.ai;*.png;*.jpg;*.jpeg;*.bmp|Gambar (*.png;*.jpg;*.jpeg;*.bmp)|*.png;*.jpg;*.jpeg;*.bmp|Vektor (*.svg;*.pdf;*.ai)|*.svg;*.pdf;*.ai|Semua File (*.*)|*.*||'
      path = UI.openpanel('Pilih File Vektor / Gambar (SVG / PDF / AI / PNG / JPG)', '', filter)
      return if path.nil? || path.empty?

      @vec_threshold = 128
      @vec_invert = false
      load_vector_from_path(path, 1, @vec_curve_segs, reset_width: true)
    end

    def handle_dropped_vector_file(filename, data_url)
      ext = File.extname(filename.to_s).downcase
      unless %w[.svg .pdf .ai .png .jpg .jpeg .bmp].include?(ext)
        show_dialog_message('Format tidak didukung. Pilih/tarik file .svg, .pdf, .ai, .png, atau .jpg.', true)
        return
      end

      raw_b64 = data_url.to_s.sub(/\Adata:[^,]*,/, '')
      bytes = raw_b64.unpack('m').first
      raise 'Gagal membaca isi file yang di-drop.' unless bytes && !bytes.empty?

      safe_name = File.basename(filename.to_s).gsub(/[^\w.\-]/, '_')
      safe_name = "dropped#{ext}" if safe_name.empty?
      drop_dir = File.join(Dir.tmpdir, "exd_drop_#{(Time.now.to_f * 1000).to_i}_#{rand(10_000)}")
      FileUtils.mkdir_p(drop_dir)
      tmp_path = File.join(drop_dir, safe_name)
      File.binwrite(tmp_path, bytes)

      @vec_threshold = 128
      @vec_invert = false
      load_vector_from_path(tmp_path, 1, @vec_curve_segs, reset_width: true)
    rescue StandardError => err
      show_dialog_message(err.message, true)
    end

    def load_vector_from_path(path, page, curve_segs, reset_width: false, threshold: @vec_threshold, invert: @vec_invert)
      parsed = VectorGeometry.load_file(path, page, curve_segs, threshold: threshold, invert: invert)
      @vec_path = path
      @vec_parsed = parsed
      @vec_page = page.to_i
      @vec_curve_segs = curve_segs.to_i
      @vec_threshold = threshold.to_i
      @vec_invert = !!invert

      if reset_width && parsed[:width_mm] > 0
        @vec_width_inch = [to_inch(parsed[:width_mm], 'mm'), to_inch(10.0, 'mm')].max
      end

      unless @mode == :edit && @vec_edit_group && @vec_edit_group.valid?
        reset_all_targets
        @tab = 'vector'
        @mode = :create
      end
      @hint = nil
      sync_dialog
      update_status_text
      @model.active_view.invalidate
    rescue StandardError => err
      show_dialog_message(err.message, true)
    end

    def clear_targets
      reset_all_targets
      if @tab == 'vector'
        @vec_path = nil
        @vec_parsed = nil
      end
      @coalesce_key = nil
      @hint = nil
      @model.selection.clear
      sync_dialog
      update_status_text
    end

    def round_max_radius
      return nil if @round_targets.empty?

      @round_targets.map { |t| t[:max_radius] }.min
    end

    def pick_at(view, x, y, force_loop: false)
      ph = view.pick_helper
      ph.do_pick(x, y)
      active = @model.active_entities

      best = ph.best_picked
      if (best.is_a?(Sketchup::Group) || best.is_a?(Sketchup::ComponentInstance)) && best.valid? && active.include?(best)
        if @tab == 'vector' && best.is_a?(Sketchup::Group)
          ex_vec = VectorGeometry.find_vector_at(best)
          return { type: :vector_edit, vec_id: ex_vec[:vec_id], group: best } if ex_vec
        elsif @tab == 'jpp' && best.is_a?(Sketchup::Group)
          ex_jpp = JppGeometry.find_jpp_at(best)
          return { type: :jpp_edit, jpp_id: ex_jpp[:jpp_id] } if ex_jpp
        elsif @tab == 'bend'
          ex_bend = BendGeometry.find_bend_at(best)
          return { type: :bend_edit, bend_id: ex_bend[:bend_id], entity: best } if ex_bend

          return { type: :bend_target, entity: best }
        end
      end

      return nil if @tab == 'guides'

      if @tab == 'dim'
        if (best.is_a?(Sketchup::Group) || best.is_a?(Sketchup::Dimension)) && best.valid? && active.include?(best)
          ex_dim = DimGeometry.find_dim_at(best)
          return { type: :dim_edit, dim_id: ex_dim[:dim_id], group: ex_dim[:group] } if ex_dim
        end

        if @dim_mode == 'edges'
          ed = ph.picked_edge
          if ed && ed.valid?
            return { type: :outside } unless active.include?(ed)
            return { type: :dim_edge, edge: ed }
          end
          return nil
        else
          if best && best.valid?
            return { type: :outside } unless active.include?(best)
            return { type: :dim_obj, entity: best }
          end
          return nil
        end
      end

      if @tab == 'bend'
        if best && best.valid?
          return { type: :outside } unless active.include?(best)
          return { type: :invalid_bend }
        end
        return nil
      end

      if @tab == 'vector'
        ip = Sketchup::InputPoint.new
        ip.pick(view, x, y)
        return { type: :vector_place, point: ip.position.transform(@model.edit_transform.inverse) }
      end

      if @tab == 'jpp'
        face = ph.picked_face
        if face && face.valid?
          return { type: :outside } unless active.include?(face)

          ex_jpp = JppGeometry.find_jpp_at(face)
          return { type: :jpp_edit, jpp_id: ex_jpp[:jpp_id] } if ex_jpp

          faces = (force_loop || @jpp_surface_mode) ? JppGeometry.collect_surface(face) : [face]
          return { type: :jpp_faces, faces: faces }
        end
        return nil
      end

      edge = ph.picked_edge
      if edge && edge.valid?
        return { type: :outside } unless active.include?(edge)

        if @tab == 'round'
          ex_round = RoundGeometry.find_curve_at(edge)
          return { type: :round_edit, curve_id: ex_round[:curve_id] } if ex_round

          info_3d = RoundGeometry.analyze_edge_3d(edge)
          return { type: :round_target, info: info_3d } if info_3d

          if edge.faces.size == 1
            ip = Sketchup::InputPoint.new
            ip.pick(view, x, y)
            local_pt = ip.position.transform(@model.edit_transform.inverse)
            v = edge.start.position.distance(local_pt) <= edge.end.position.distance(local_pt) ? edge.start : edge.end
            info_2d = RoundGeometry.analyze_corner_2d(v)
            return { type: :round_target, info: info_2d } if info_2d
          end
          return { type: :invalid }
        else
          ex_bevel = BevelGeometry.find_bevel_at(edge)
          return { type: :bevel_edit, bevel_id: ex_bevel[:bevel_id] } if ex_bevel

          return { type: :single_face_edge } if edge.faces.size < 2
          return { type: :invalid } if BevelGeometry.flat_edge?(edge)

          edges = if force_loop || @pick_mode == 'loop'
                    BevelGeometry.collect_loop_from_edge(edge)
                  elsif edge.curve
                    edge.curve.edges.select { |ed| ed.valid? && !BevelGeometry.flat_edge?(ed) }
                  else
                    [edge]
                  end
          return { type: :bevel_edges, edges: edges }
        end
      end

      face = ph.picked_face
      if face && face.valid?
        return { type: :outside } unless active.include?(face)

        if @tab == 'round'
          ex_round = RoundGeometry.find_curve_at(face)
          return { type: :round_edit, curve_id: ex_round[:curve_id] } if ex_round
        elsif @tab == 'bevel'
          ex_bevel = BevelGeometry.find_bevel_at(face)
          return { type: :bevel_edit, bevel_id: ex_bevel[:bevel_id] } if ex_bevel

          if force_loop || @pick_mode == 'loop'
            edges = face.outer_loop.edges.select { |ed| ed.valid? && !BevelGeometry.flat_edge?(ed) }
            return { type: :bevel_edges, edges: edges } unless edges.empty?
          end
        end
      end

      nil
    end

    def onMouseMove(_flags, x, y, view)
      picked = pick_at(view, x, y)
      new_hover = nil
      new_hint = nil

      if picked
        case picked[:type]
        when :round_target, :round_edit, :bevel_edges, :bevel_edit, :jpp_faces, :jpp_edit, :vector_edit, :bend_target, :bend_edit, :dim_obj, :dim_edge, :dim_edit
          new_hover = picked
        when :outside
          new_hint = 'Buka grup/komponen (double-click) untuk mengedit geometri di dalamnya.'
        when :invalid_bend
          new_hint = 'Bend hanya bekerja pada objek Group atau Component. Klik kanan -> Make Group terlebih dahulu.'
        when :single_face_edge
          new_hint = 'Edge ini hanya menempel pada 1 bidang (sisi terbuka/bolong). Tutup dulu bidangnya agar bisa di-Bevel 3D.'
        when :invalid
          new_hint = 'Edge ini datar atau tidak membentuk sudut antar 2 bidang.'
        end
      end

      if new_hover != @hover || new_hint != @hint
        @hover = new_hover
        @hint = new_hint
        update_status_text
        view.invalidate
      end
    end

    def onLButtonDown(flags, x, y, view)
      picked = pick_at(view, x, y)
      return unless picked

      if picked[:type] == :outside
        show_dialog_message('Buka grup/komponen (double-click) terlebih dahulu.', true)
        return
      elsif picked[:type] == :invalid_bend
        show_dialog_message('Bend hanya bekerja pada Group atau Component (Make Group terlebih dahulu).', true)
        return
      elsif picked[:type] == :single_face_edge
        show_dialog_message('Edge ini hanya menempel pada 1 bidang (sisi terbuka/bolong). Tutup dulu bidangnya agar bisa di-Bevel 3D.', true)
        return
      elsif picked[:type] == :invalid
        show_dialog_message('Pilih edge sudut antara 2 bidang.', true)
        return
      end

      shift_held = (flags & COPY_MODIFIER_MASK) != 0

      case picked[:type]
      when :dim_edit
        @coalesce_key = nil
        enter_dim_edit(picked[:dim_id], picked[:group])
      when :dim_obj
        ent = picked[:entity]
        if shift_held && @tab == 'dim' && @mode == :create && @dim_plan && @dim_plan[:kind] == :bounds
          list = @dim_targets.include?(ent) ? (@dim_targets - [ent]) : (@dim_targets + [ent])
          list.empty? ? clear_targets : set_dim_bounds(list)
        else
          set_dim_bounds([ent])
        end
      when :dim_edge
        ed = picked[:edge]
        if shift_held && @tab == 'dim' && @mode == :create && @dim_plan && @dim_plan[:kind] == :edges
          list = @dim_edges.include?(ed) ? (@dim_edges - [ed]) : (@dim_edges + [ed])
          list.empty? ? clear_targets : set_dim_edges(list)
        else
          set_dim_edges([ed])
        end
      when :bend_edit
        @coalesce_key = nil
        enter_bend_edit(picked[:bend_id], picked[:entity])
      when :bend_target
        set_bend_target(picked[:entity])
      when :vector_edit
        @coalesce_key = nil
        enter_vector_edit(picked[:vec_id], picked[:group])
      when :vector_place
        if @mode == :create && @vec_parsed
          @vec_origin = picked[:point]
          show_dialog_message('Titik penempatan dipindahkan. Klik Buat 3D Object untuk menerapkan.', false)
        end
      when :round_edit
        cid = picked[:curve_id]
        if shift_held && @tab == 'round' && @mode == :edit
          ids = @round_edit_ids.include?(cid) ? (@round_edit_ids - [cid]) : (@round_edit_ids + [cid])
          ids.empty? ? clear_targets : enter_round_edit(ids)
        else
          @coalesce_key = nil
          enter_round_edit([cid])
        end
      when :bevel_edit
        bid = picked[:bevel_id]
        if shift_held && @tab == 'bevel' && @mode == :edit
          ids = @bevel_edit_ids.include?(bid) ? (@bevel_edit_ids - [bid]) : (@bevel_edit_ids + [bid])
          ids.empty? ? clear_targets : enter_bevel_edit(ids)
        else
          @coalesce_key = nil
          enter_bevel_edit([bid])
        end
      when :jpp_edit
        @coalesce_key = nil
        enter_jpp_edit([picked[:jpp_id]])
      when :round_target
        info = picked[:info]
        if shift_held && @tab == 'round' && @mode == :create
          idx = @round_targets.index { |t| same_round_target?(t, info) }
          list = idx ? @round_targets.reject.with_index { |_, i| i == idx } : (@round_targets + [info])
          list.empty? ? clear_targets : enter_round_create(list, auto_radius: false)
        else
          enter_round_create([info], auto_radius: @round_targets.empty? && @round_edit_ids.empty?)
        end
      when :bevel_edges
        clicked = picked[:edges]
        if shift_held && @tab == 'bevel' && @mode == :create
          if (clicked - @bevel_edges).empty?
            rem = @bevel_edges - clicked
            rem.empty? ? clear_targets : set_bevel_edges(rem, auto_radius: false)
          else
            set_bevel_edges(@bevel_edges + clicked, auto_radius: false)
          end
        else
          set_bevel_edges(clicked, auto_radius: @bevel_edges.empty? && @bevel_edit_ids.empty?)
        end
      when :jpp_faces
        clicked = picked[:faces]
        if shift_held && @tab == 'jpp' && @mode == :create
          if (clicked - @jpp_faces).empty?
            rem = @jpp_faces - clicked
            rem.empty? ? clear_targets : set_jpp_faces(rem)
          else
            set_jpp_faces(@jpp_faces + clicked)
          end
        else
          set_jpp_faces(clicked)
        end
      end

      view.invalidate
    end

    def onLButtonDoubleClick(_flags, x, y, view)
      if @tab == 'bevel'
        picked = pick_at(view, x, y, force_loop: true)
        if picked && picked[:type] == :bevel_edges
          set_bevel_edges(picked[:edges], auto_radius: @bevel_edges.empty?)
          view.invalidate
        end
      elsif @tab == 'jpp'
        picked = pick_at(view, x, y, force_loop: true)
        if picked && picked[:type] == :jpp_faces
          set_jpp_faces(picked[:faces])
          view.invalidate
        end
      end
    end

    def same_round_target?(a, b)
      return false unless a[:kind] == b[:kind]

      a[:kind] == :edge_3d ? (a[:edge] == b[:edge]) : (a[:vertex] == b[:vertex])
    end

    def onKeyDown(key, _repeat, _flags, view)
      if key == 13
        if @tab == 'jpp'
          execute_apply(@jpp_dist_inch, @segments, @style, false)
        elsif @tab == 'vector'
          execute_vector_apply(false)
        elsif @tab == 'bend'
          execute_bend_apply(false)
      elsif @tab == 'dim'
          execute_dim_apply(false)
        else
          execute_apply(@radius_inch, @segments, @style, false)
        end
        view.invalidate
        return true
      end
      false
    end

    def onUserText(text, view)
      raw = text.strip
      return if raw.empty?

      if @tab == 'dim'
        len = Sketchup.parse_length(raw)
        if len && len.to_f > 0.1
          @dim_offset_inch = len.to_f
          sync_dialog
          view.invalidate
        else
          Sketchup.status_text = 'Masukkan jarak offset dimensi valid (mis. 15cm, 200mm).'
        end
        return
      end

      if @tab == 'bend'
        if raw =~ /\A(\d+)\s*s\z/i
          @bend_segments = Regexp.last_match(1).to_i.clamp(2, 48)
          sync_dialog
          view.invalidate
          return
        end

        val = raw.sub(/°\z/, '').to_f
        if raw =~ /\A[+-]?\d+(?:\.\d+)?°?\z/ && val.abs <= 360.0
          @bend_angle = val
          sync_dialog
          view.invalidate
        else
          Sketchup.status_text = 'Masukkan sudut valid (-360 s/d 360, mis. 90, -45) atau segmen (mis. 16s).'
        end
        return
      end

      if @tab == 'jpp'
        sign = raw.start_with?('-') ? -1.0 : 1.0
        clean = raw.sub(/\A[+-]/, '')
        len = Sketchup.parse_length(clean)
        if len && len.to_f > JppGeometry::MIN_DIST
          @jpp_dist_inch = len.to_f * sign
          sync_dialog
          view.invalidate
        else
          Sketchup.status_text = 'Masukkan jarak valid (mis. 20mm, -15mm, 2cm).'
        end
        return
      end

      if @tab == 'vector'
        len = Sketchup.parse_length(raw)
        if len && len.to_f > VectorGeometry::MIN_SEG
          @vec_extrude_inch = len.to_f
          sync_dialog
          view.invalidate
        else
          Sketchup.status_text = 'Masukkan tinggi extrude valid (mis. 20mm, 5cm).'
        end
        return
      end

      if raw =~ /\A(\d+)\s*s\z/i
        max_s = @tab == 'bevel' ? 32 : 64
        @segments = Regexp.last_match(1).to_i.clamp(2, max_s)
        sync_dialog
        view.invalidate
        return
      end

      len = Sketchup.parse_length(raw)
      if len && len.to_f > RoundGeometry::MIN_CHORD
        @radius_inch = len.to_f
        sync_dialog
        view.invalidate
      else
        Sketchup.status_text = 'Masukkan ukuran valid (mis. 10mm, 1cm) atau jumlah segmen (mis. 12s).'
      end
    end

    def getExtents
      bb = Geom::BoundingBox.new
      tr = @model.edit_transform
      @round_targets.each do |t|
        t[:kind] == :edge_3d ? bb.add(t[:p0].transform(tr), t[:p1].transform(tr)) : bb.add(t[:p0].transform(tr))
      end
      @bevel_edges.each do |ed|
        next unless ed.valid?

        bb.add(ed.start.position.transform(tr), ed.end.position.transform(tr))
      end
      @jpp_faces.each do |f|
        next unless f.valid?

        f.vertices.each { |v| bb.add(v.position.transform(tr)) }
      end
      if @tab == 'vector' && @vec_parsed && @vec_parsed[:width_mm] > 0
        h_in = @vec_width_inch * (@vec_parsed[:height_mm] / @vec_parsed[:width_mm])
        o = @vec_origin
        bb.add(o.transform(tr), o.offset([@vec_width_inch, h_in, @vec_extrude_inch]).transform(tr))
      end
      if @tab == 'dim' && @dim_plan
        specs = DimGeometry.build_dim_specs(
          @dim_plan, @dim_offset_inch,
          show_x: @dim_show_x, show_y: @dim_show_y, show_z: @dim_show_z,
          placement: @dim_placement, dim_mode: @dim_mode, dim_view: @dim_view,
          flip_side: @dim_flip_side, show_suffix: @dim_show_suffix
        )
        specs.each do |sp|
          bb.add(sp[:p0].transform(tr), sp[:p1].transform(tr), sp[:p0].offset(sp[:offset]).transform(tr), sp[:p1].offset(sp[:offset]).transform(tr))
        end
      end

      if @tab == 'bend' && @bend_target && @bend_target.valid?
        bb_ent = @bend_target.bounds
        (0..7).each { |i| bb.add(bb_ent.corner(i).transform(tr)) }
      end
      bb
    end

    def draw(view)
      tr = @model.edit_transform

      if @hover
        case @hover[:type]
        when :round_target
          draw_round_target(view, @hover[:info], tr, Sketchup::Color.new(250, 204, 21, 230), 4)
        when :round_edit
          draw_round_highlight(view, @hover[:curve_id], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        when :bevel_edges
          draw_edges(view, @hover[:edges], tr, Sketchup::Color.new(250, 204, 21, 230), 4)
        when :bevel_edit
          draw_bevel_highlight(view, @hover[:bevel_id], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        when :jpp_faces
          draw_faces_tint(view, @hover[:faces], tr, Sketchup::Color.new(250, 204, 21, 70), Sketchup::Color.new(250, 204, 21, 230))
        when :jpp_edit
          draw_jpp_highlight(view, @hover[:jpp_id], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        when :vector_edit
          draw_group_box(view, @hover[:group], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        when :bend_target, :bend_edit
          draw_group_box(view, @hover[:entity], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        when :dim_obj
          if @hover[:entity].is_a?(Sketchup::Face)
            draw_faces_tint(view, [@hover[:entity]], tr, Sketchup::Color.new(250, 204, 21, 70), Sketchup::Color.new(250, 204, 21, 230))
          else
            draw_group_box(view, @hover[:entity], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
          end
        when :dim_edge
          draw_edges(view, [@hover[:edge]], tr, Sketchup::Color.new(250, 204, 21, 230), 4)
        when :dim_edit
          draw_group_box(view, @hover[:group], tr, Sketchup::Color.new(250, 204, 21, 220), 3)
        end
      end

      if @tab == 'round'
        if @mode == :create && !@round_targets.empty?
          @round_targets.each do |info|
            draw_round_target(view, info, tr, Sketchup::Color.new(248, 113, 113, 210), 2, '-')
            draw_round_preview(view, info, tr)
          end
        elsif @mode == :edit && !@round_edit_ids.empty?
          @round_edit_ids.each { |cid| draw_round_highlight(view, cid, tr, Sketchup::Color.new(52, 211, 153, 240), 3) }
        end
      elsif @tab == 'bevel'
        if @mode == :create && @bevel_plan
          draw_edges(view, @bevel_plan[:edges], tr, Sketchup::Color.new(248, 113, 113, 190), 2, '-')
          draw_bevel_preview(view, @bevel_plan, tr)
        elsif @mode == :edit && !@bevel_edit_ids.empty?
          @bevel_edit_ids.each { |bid| draw_bevel_highlight(view, bid, tr, Sketchup::Color.new(52, 211, 153, 240), 3) }
        end
      elsif @tab == 'jpp'
        if @mode == :create && @jpp_plan
          draw_faces_tint(view, @jpp_plan[:faces], tr, Sketchup::Color.new(59, 130, 246, 55), Sketchup::Color.new(248, 113, 113, 200))
          draw_jpp_preview(view, @jpp_plan, tr)
        elsif @mode == :edit && !@jpp_edit_ids.empty?
          @jpp_edit_ids.each { |jid| draw_jpp_highlight(view, jid, tr, Sketchup::Color.new(52, 211, 153, 240), 3) }
        end
      elsif @tab == 'bend'
        if @mode == :create && @bend_target && @bend_target.valid? && @bend_plan
          draw_group_box(view, @bend_target, tr, Sketchup::Color.new(248, 113, 113, 160), 1)
          draw_bend_preview(view, tr)
        elsif @mode == :edit && @bend_target && @bend_target.valid?
          draw_group_box(view, @bend_target, tr, Sketchup::Color.new(52, 211, 153, 240), 3)
        end
      elsif @tab == 'dim'
        if @mode == :create && @dim_plan
          draw_dim_preview(view, tr)
        end
      elsif @tab == 'guides'
        CompositionGuides.draw_guides(view) unless CompositionGuides.overlay_active?
      else
        if @mode == :create && @vec_parsed
          draw_vector_preview(view, tr)
        elsif @mode == :edit && @vec_edit_group && @vec_edit_group.valid?
          draw_group_box(view, @vec_edit_group, tr, Sketchup::Color.new(52, 211, 153, 240), 3)
        end
      end
      CompositionGuides.draw_guides(view) if @tab != 'guides' && !CompositionGuides.overlay_active?
    end

    def draw_dim_preview(view, tr)
      return unless @dim_plan

      specs = DimGeometry.build_dim_specs(
        @dim_plan, @dim_offset_inch,
        show_x: @dim_show_x, show_y: @dim_show_y, show_z: @dim_show_z,
        placement: @dim_placement, dim_mode: @dim_mode, dim_view: @dim_view,
        flip_side: @dim_flip_side, show_suffix: @dim_show_suffix
      )
      return if specs.empty?

      ext_lines = []
      dim_lines = []
      labels = []

      specs.each do |sp|
        p0 = sp[:p0].transform(tr)
        p1 = sp[:p1].transform(tr)
        q0 = sp[:p0].offset(sp[:offset]).transform(tr)
        q1 = sp[:p1].offset(sp[:offset]).transform(tr)
        ext_lines.push(p0, q0, p1, q1)
        dim_lines.push(q0, q1)

        mid = Geom::Point3d.linear_combination(0.5, q0, 0.5, q1)
        lbl = DimGeometry.format_dim_label(sp[:length], @unit, sp[:suffix], @dim_step)
        labels << [mid, lbl]
      end

      view.drawing_color = Sketchup::Color.new(148, 163, 184, 180)
      view.line_width = 1
      view.line_stipple = '-'
      view.draw(GL_LINES, ext_lines) unless ext_lines.empty?

      view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
      view.line_width = 2
      view.line_stipple = ''
      view.draw(GL_LINES, dim_lines) unless dim_lines.empty?

      labels.each do |pt, txt|
        scr = view.screen_coords(pt)
        view.draw_text(Geom::Point3d.new(scr.x + 6, scr.y - 8, 0), txt, color: Sketchup::Color.new(224, 242, 254))
      end
    rescue StandardError
      nil
    end

    def draw_bend_preview(view, tr)
      return unless @bend_target && @bend_target.valid? && @bend_plan

      bb = @bend_plan[:bounds]
      ent_tr = tr * @bend_target.transformation
      segs = [@bend_segments, 16].max.clamp(4, 24)
      axis = @bend_plane.to_s.start_with?('y') ? 'y' : 'x'

      xs = [bb.min.x, bb.max.x]
      ys = [bb.min.y, bb.max.y]
      zs = [bb.min.z, bb.max.z]

      sample_pt = lambda do |u, cy, cz|
        pt = if axis == 'x'
               Geom::Point3d.new(bb.min.x + (bb.max.x - bb.min.x) * u, cy, cz)
             else
               Geom::Point3d.new(cy, bb.min.y + (bb.max.y - bb.min.y) * u, cz)
             end
        BendGeometry.map_point(pt, bb, @bend_angle, @bend_plane).transform(ent_tr)
      end

      corners = axis == 'x' ? [[ys[0], zs[0]], [ys[1], zs[0]], [ys[1], zs[1]], [ys[0], zs[1]]] :
                              [[xs[0], zs[0]], [xs[1], zs[0]], [xs[1], zs[1]], [xs[0], zs[1]]]

      lines = []
      # Longitudinal rails along the 4 edges of the bounding box
      corners.each do |c1, c2|
        (0...segs).each do |i|
          p0 = sample_pt.call(i.to_f / segs, c1, c2)
          p1 = sample_pt.call((i + 1).to_f / segs, c1, c2)
          lines.push(p0, p1)
        end
      end

      # Cross-section ribs
      rib_step = [segs / 6, 1].max
      (0..segs).each do |i|
        next unless i == 0 || i == segs || (i % rib_step).zero?

        u = i.to_f / segs
        ring = corners.map { |c1, c2| sample_pt.call(u, c1, c2) }
        lines.push(ring[0], ring[1], ring[1], ring[2], ring[2], ring[3], ring[3], ring[0])
      end

      unless lines.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 2
        view.line_stipple = ''
        view.draw(GL_LINES, lines)
      end

      mid = sample_pt.call(0.5, corners[2][0], corners[2][1])
      scr = view.screen_coords(mid)
      lbl = "#{@bend_angle.round(1)}° · #{@bend_plane.upcase} · #{@bend_segments} seg"
      view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 10, 0), lbl, color: Sketchup::Color.new(224, 242, 254))
    rescue StandardError
      nil
    end

    def draw_group_box(view, grp, tr, color, width)
      return unless grp && grp.valid?

      bb = grp.bounds
      pts = [
        bb.corner(0), bb.corner(1), bb.corner(1), bb.corner(3), bb.corner(3), bb.corner(2), bb.corner(2), bb.corner(0),
        bb.corner(4), bb.corner(5), bb.corner(5), bb.corner(7), bb.corner(7), bb.corner(6), bb.corner(6), bb.corner(4),
        bb.corner(0), bb.corner(4), bb.corner(1), bb.corner(5), bb.corner(2), bb.corner(6), bb.corner(3), bb.corner(7)
      ].map { |p| p.transform(tr) }
      view.drawing_color = color
      view.line_width = width
      view.line_stipple = ''
      view.draw(GL_LINES, pts)
    end

    def draw_vector_preview(view, tr)
      polys = VectorGeometry.scaled_polylines(@vec_parsed, @vec_width_inch, @vec_mode_3d, @vec_stroke_inch)
      return if polys.empty?

      ox = @vec_origin.x
      oy = @vec_origin.y
      oz = @vec_origin.z
      show_h = (@vec_mode_3d == 'extrude' || @vec_mode_3d == 'stroke_3d') ? @vec_extrude_inch : 0.0
      has_ext = show_h.abs >= VectorGeometry::MIN_SEG

      base_lines = []
      top_lines = []
      vert_lines = []
      wall_tris = []

      polys.each do |pl|
        pts = pl[:pts]
        next if pts.size < 2

        count = pl[:closed] ? pts.size : pts.size - 1
        (0...count).each do |i|
          p0 = pts[i]
          p1 = pts[(i + 1) % pts.size]
          b0 = Geom::Point3d.new(ox + p0[0], oy + p0[1], oz).transform(tr)
          b1 = Geom::Point3d.new(ox + p1[0], oy + p1[1], oz).transform(tr)
          base_lines.push(b0, b1)
          next unless has_ext

          t0 = Geom::Point3d.new(ox + p0[0], oy + p0[1], oz + show_h).transform(tr)
          t1 = Geom::Point3d.new(ox + p1[0], oy + p1[1], oz + show_h).transform(tr)
          top_lines.push(t0, t1)
          wall_tris.push(b0, b1, t1, b0, t1, t0)

          # Draw crisp vertical corner ribs (skip smooth curve interiors except endpoints)
          if !pl[:closed] && (i == 0 || i == count - 1)
            vert_lines.push(b0, t0)
            vert_lines.push(b1, t1) if i == count - 1
          else
            prev_p = pts[(i - 1) % pts.size]
            v_prev = [p0[0] - prev_p[0], p0[1] - prev_p[1]]
            v_next = [p1[0] - p0[0], p1[1] - p0[1]]
            l1 = Math.hypot(v_prev[0], v_prev[1])
            l2 = Math.hypot(v_next[0], v_next[1])
            if l1 > 1.0e-6 && l2 > 1.0e-6
              dot = (v_prev[0] * v_next[0] + v_prev[1] * v_next[1]) / (l1 * l2)
              vert_lines.push(b0, t0) if dot < 0.92
            else
              vert_lines.push(b0, t0)
            end
          end
        end
      end

      unless wall_tris.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 70)
        view.draw(GL_TRIANGLES, wall_tris)
      end
      unless base_lines.empty?
        view.drawing_color = has_ext ? Sketchup::Color.new(148, 163, 184, 190) : Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = has_ext ? 1 : 2
        view.line_stipple = ''
        view.draw(GL_LINES, base_lines)
      end
      unless vert_lines.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 210)
        view.line_width = 1
        view.line_stipple = ''
        view.draw(GL_LINES, vert_lines)
      end
      unless top_lines.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 2
        view.line_stipple = ''
        view.draw(GL_LINES, top_lines)
      end

      scr = view.screen_coords(@vec_origin.transform(tr))
      lbl = "Vector 3D · W #{format_val(@vec_width_inch)} · H #{format_val(show_h)} #{@unit}"
      view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 12, 0), lbl, color: Sketchup::Color.new(224, 242, 254))
    rescue StandardError
      nil
    end

    def draw_faces_tint(view, faces, tr, fill_color, edge_color)
      tris = []
      lines = []
      faces.each do |f|
        next unless f.valid?

        mesh = f.mesh
        pts = mesh.points.map { |p| p.transform(tr) }
        mesh.polygons.each do |poly|
          i0, i1, i2 = poly.map { |idx| idx.abs - 1 }
          tris.push(pts[i0], pts[i1], pts[i2]) if pts[i0] && pts[i1] && pts[i2]
        end
        f.outer_loop.edges.each do |ed|
          lines.push(ed.start.position.transform(tr), ed.end.position.transform(tr))
        end
      end
      unless tris.empty?
        view.drawing_color = fill_color
        view.draw(GL_TRIANGLES, tris)
      end
      unless lines.empty?
        view.drawing_color = edge_color
        view.line_width = 2
        view.line_stipple = ''
        view.draw(GL_LINES, lines)
      end
    end

    def draw_jpp_highlight(view, jpp_id, tr, color, width)
      active = @model.active_entities
      grp = active.grep(Sketchup::Group).find { |g| g.valid? && g.get_attribute(JppGeometry::DICT_ENTITY, 'jpp_id') == jpp_id }
      if grp
        draw_group_box(view, grp, tr, color, width)
        return
      end

      items = JppGeometry.jpp_entities(active, jpp_id)
      pts = []
      items[:edges].each do |ed|
        next unless ed.valid?

        pts.push(ed.start.position.transform(tr), ed.end.position.transform(tr))
      end
      return if pts.empty?

      view.drawing_color = color
      view.line_width = width
      view.line_stipple = ''
      view.draw(GL_LINES, pts)
    end

    def draw_jpp_preview(view, plan, tr)
      return if @jpp_dist_inch.abs < JppGeometry::MIN_DIST

      comp = JppGeometry.compute_preview(plan, @jpp_dist_inch, @jpp_mode, @jpp_vec_axis, @jpp_borders)
      tris = []
      lines = []

      comp[:face_data].each do |fd|
        pts = fd[:outer_new].map { |p| p.transform(tr) }
        next if pts.size < 3

        (0...pts.size).each { |i| lines.push(pts[i], pts[(i + 1) % pts.size]) }
        (1...(pts.size - 1)).each { |i| tris.push(pts[0], pts[i], pts[i + 1]) }
      end

      comp[:wall_quads].each do |wq|
        pts = wq[:pts].map { |p| p.transform(tr) }
        tris.push(pts[0], pts[1], pts[2], pts[0], pts[2], pts[3])
        lines.push(pts[1], pts[2], pts[0], pts[3])
      end

      unless tris.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 85)
        view.draw(GL_TRIANGLES, tris)
      end
      unless lines.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 2
        view.line_stipple = ''
        view.draw(GL_LINES, lines)
      end

      first_fd = comp[:face_data].first
      if first_fd && !first_fd[:outer_new].empty?
        anchor = first_fd[:outer_new].first.transform(tr)
        scr = view.screen_coords(anchor)
        sign_str = @jpp_dist_inch >= 0 ? '+' : ''
        lbl = "JPP #{sign_str}#{format_val(@jpp_dist_inch)} #{@unit} · #{@jpp_mode.upcase}"
        view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 12, 0), lbl, color: Sketchup::Color.new(224, 242, 254))
      end
    rescue StandardError
      nil
    end

    def draw_edges(view, edges, tr, color, width, stipple = '')
      pts = []
      edges.each do |ed|
        next unless ed.valid?

        pts << ed.start.position.transform(tr)
        pts << ed.end.position.transform(tr)
      end
      return if pts.empty?

      view.drawing_color = color
      view.line_width = width
      view.line_stipple = stipple
      view.draw(GL_LINES, pts)
      view.line_stipple = ''
    end

    def draw_round_target(view, info, tr, color, width, stipple = '')
      view.drawing_color = color
      view.line_width = width
      view.line_stipple = stipple
      if info[:kind] == :edge_3d && info[:edge].valid?
        view.draw(GL_LINES, [info[:p0].transform(tr), info[:p1].transform(tr)])
      elsif info[:kind] == :corner_2d && info[:vertex].valid?
        p0 = info[:p0].transform(tr)
        p1 = info[:e1].other_vertex(info[:vertex]).position.transform(tr)
        p2 = info[:e2].other_vertex(info[:vertex]).position.transform(tr)
        view.draw(GL_LINES, [p0, p1, p0, p2])
      end
      view.line_stipple = ''
    end

    def draw_round_highlight(view, curve_id, tr, color, width)
      items = RoundGeometry.curve_entities(@model.active_entities, curve_id)
      pts = []
      items[:edges].each do |ed|
        next unless ed.valid?
        next if ed.get_attribute(RoundGeometry::DICT_ENTITY, 'role') == 'mid'

        pts << ed.start.position.transform(tr)
        pts << ed.end.position.transform(tr)
      end
      return if pts.empty?

      view.drawing_color = color
      view.line_width = width
      view.line_stipple = ''
      view.draw(GL_LINES, pts)
    end

    def draw_bevel_highlight(view, bevel_id, tr, color, width)
      items = BevelGeometry.bevel_entities(@model.active_entities, bevel_id)
      pts = []
      items[:edges].each do |ed|
        next unless ed.valid?
        role = ed.get_attribute(BevelGeometry::DICT_ENTITY, 'role')
        next unless role == 'rail_a' || role == 'rail_b' || role == 'cap_arc'

        pts << ed.start.position.transform(tr)
        pts << ed.end.position.transform(tr)
      end
      return if pts.empty?

      view.drawing_color = color
      view.line_width = width
      view.line_stipple = ''
      view.draw(GL_LINES, pts)
    end

    def draw_round_preview(view, info, tr)
      safe_r = [@radius_inch, info[:max_radius] * 0.99].min
      return if safe_r <= RoundGeometry::MIN_CHORD

      geom = RoundGeometry.compute_curve_points(info, safe_r, @segments, @style)
      if geom[:kind] == :edge_3d
        bot = geom[:bot_pts].map { |p| p.transform(tr) }
        top = geom[:top_pts].map { |p| p.transform(tr) }
        tris = []
        lines = []
        (0...(bot.size - 1)).each do |k|
          tris.push(bot[k], bot[k + 1], top[k + 1], bot[k], top[k + 1], top[k])
          lines.push(bot[k], bot[k + 1], top[k], top[k + 1])
        end
        lines.push(bot.first, top.first, bot.last, top.last)
        unless tris.empty?
          view.drawing_color = Sketchup::Color.new(56, 189, 248, 85)
          view.draw(GL_TRIANGLES, tris)
        end
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 3
        view.line_stipple = ''
        view.draw(GL_LINES, lines)

        mid_idx = bot.size / 2
        label_pt = Geom::Point3d.linear_combination(0.5, bot[mid_idx], 0.5, top[mid_idx])
        scr = view.screen_coords(label_pt)
        lbl = "R #{format_val(safe_r)} #{@unit}" + (@style == 'chamfer' ? ' · Chamfer' : " · #{@segments} seg")
        view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 10, 0), lbl, color: Sketchup::Color.new(224, 242, 254))
      else
        arc = geom[:arc_pts].map { |p| p.transform(tr) }
        lines = []
        (0...(arc.size - 1)).each { |k| lines.push(arc[k], arc[k + 1]) }
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 3
        view.line_stipple = ''
        view.draw(GL_LINES, lines)
        scr = view.screen_coords(arc[arc.size / 2])
        view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 10, 0), "R #{format_val(safe_r)} #{@unit}", color: Sketchup::Color.new(224, 242, 254))
      end
    rescue StandardError
      nil
    end

    def draw_bevel_preview(view, plan, tr)
      safe_r = [@radius_inch, plan[:max_radius] * 0.99].min
      return if safe_r <= BevelGeometry::MIN_CHORD

      comp = BevelGeometry.compute_bevel(plan, safe_r, @segments, @style)
      seg_count = comp[:seg_count]
      end_pts = comp[:edge_end_pts]
      tris = []
      lines = []

      plan[:edge_info].each do |eid, info|
        p0 = end_pts[[eid, info[:v0].object_id]][:pts].map { |p| p.transform(tr) }
        p1 = end_pts[[eid, info[:v1].object_id]][:pts].map { |p| p.transform(tr) }
        lines.push(p0.first, p1.first, p0.last, p1.last)
        (0...seg_count).each do |k|
          lines.push(p0[k], p0[k + 1], p1[k], p1[k + 1])
          tris.push(p0[k], p1[k], p1[k + 1], p0[k], p1[k + 1], p0[k + 1])
        end
      end

      comp[:patches_3way].each do |patch|
        grid = patch[:grid].map { |row| row.map { |p| p.transform(tr) } }
        (0...seg_count).each do |row|
          u = grid[row]
          l = grid[row + 1]
          (0..row).each do |col|
            tris.push(u[col], l[col], l[col + 1])
            tris.push(u[col], l[col + 1], u[col + 1]) if col < row
          end
        end
      end

      unless tris.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 85)
        view.draw(GL_TRIANGLES, tris)
      end
      unless lines.empty?
        view.drawing_color = Sketchup::Color.new(56, 189, 248, 255)
        view.line_width = 2
        view.line_stipple = ''
        view.draw(GL_LINES, lines)
      end

      first_info = plan[:edge_info].values.first
      if first_info
        mid = Geom::Point3d.linear_combination(0.5, first_info[:p0], 0.5, first_info[:p1]).transform(tr)
        scr = view.screen_coords(mid)
        lbl = "R #{format_val(safe_r)} #{@unit}" + (@style == 'chamfer' ? ' · Bevel' : " · #{seg_count} seg")
        view.draw_text(Geom::Point3d.new(scr.x + 10, scr.y - 10, 0), lbl, color: Sketchup::Color.new(224, 242, 254))
      end
    rescue StandardError
      nil
    end

    def format_val(inches)
      v = to_unit(inches)
      @unit == 'm' ? format('%.3f', v) : format('%.1f', v).sub(/\.0\z/, '')
    end

    def update_status_text
      if @tab == 'jpp'
        Sketchup.vcb_label = 'Jarak JPP'
        Sketchup.vcb_value = "#{format_val(@jpp_dist_inch)} #{@unit}"
      elsif @tab == 'vector'
        Sketchup.vcb_label = 'Tinggi 3D'
        Sketchup.vcb_value = "#{format_val(@vec_extrude_inch)} #{@unit}"
      elsif @tab == 'bend'
        Sketchup.vcb_label = 'Sudut Bend'
        Sketchup.vcb_value = "#{@bend_angle.round(1).to_s.sub(/\.0\z/, '')}°"
      elsif @tab == 'dim'
        Sketchup.vcb_label = 'Offset Dimensi'
        Sketchup.vcb_value = "#{format_val(@dim_offset_inch)} #{@unit}"
      else
        Sketchup.vcb_label = @tab == 'bevel' ? 'Offset/Radius' : 'Radius'
        Sketchup.vcb_value = "#{format_val(@radius_inch)} #{@unit}"
      end

      if @hint
        Sketchup.status_text = @hint
      elsif @mode == :edit
        Sketchup.status_text = "EXD Power Bar [#{@tab.upcase} · Edit Modular]: ubah nilai di panel atau klik item lain."
      elsif @mode == :create
        if @tab == 'vector'
          Sketchup.status_text = 'Tab Vector 3D: Klik model untuk atur titik letak, atur ukuran/ketebalan di panel lalu Terapkan.'
        elsif @tab == 'bend'
          Sketchup.status_text = 'Tab Bend: Atur sumbu, sudut (-360..360°), dan segmen di panel lalu Terapkan Bend.'
      elsif @tab == 'dim'
          Sketchup.status_text = 'Tab Dimensi: Atur mode, sumbu W/D/H, dan offset lalu klik Pasang Dimensi (Shift+Klik = tambah).'
        else
          cnt = @tab == 'bevel' ? @bevel_edges.size : (@tab == 'jpp' ? @jpp_faces.size : @round_targets.size)
          Sketchup.status_text = "EXD Power Bar [#{@tab.upcase}]: #{cnt} target dipilih. Atur nilai lalu Enter/Terapkan."
        end
      elsif @tab == 'guides'
        Sketchup.status_text = 'Tab Guides: Aktifkan grid komposisi & rasio kamera (tetap tampil saat Orbit/Pan di SU 2023+).'
      elsif @tab == 'dim'
        Sketchup.status_text = 'Tab Dimensi: Klik Group/Component/Face (atau Edge pada mode Per Edge) untuk info & dimensi otomatis.'
      elsif @tab == 'bend'
        Sketchup.status_text = 'Tab Bend (TrueBend): Klik Group atau Component yang ingin dibengkokkan secara modular.'
      elsif @tab == 'vector'
        Sketchup.status_text = 'Tab Vector 3D: Klik atau Drag & Drop file (SVG/PDF/AI/PNG/JPG) ke panel.'
      elsif @tab == 'jpp'
        Sketchup.status_text = 'Tab JPP: Klik face / permukaan lengkung (Shift+Klik untuk banyak face).'
      elsif @tab == 'bevel'
        Sketchup.status_text = 'Tab Bevel: Klik edge / loop kurva / face untuk membulatkan atau bevel tepi.'
      else
        Sketchup.status_text = 'Tab Round: Klik garis edge sudut untuk melengkungkan sudut secara modular.'
      end
    end

    def open_dialog
      if dialog_open?
        @dialog.bring_to_front if @dialog.respond_to?(:bring_to_front)
        sync_dialog if @dialog_ready
        return
      end

      close_dialog_safely
      dialog = UI::HtmlDialog.new(
        dialog_title: 'EXD Power Bar',
        preferences_key: 'com.exd.power_bar',
        scrollable: true,
        resizable: true,
        width: 410,
        height: 675,
        min_width: 365,
        min_height: 540,
        style: UI::HtmlDialog::STYLE_DIALOG
      )
      @dialog = dialog
      @dialog_ready = false
      dialog.set_file(File.join(__dir__, 'dialog.html'))

      add_cb(dialog, 'ready') do |_ctx|
        @dialog_ready = true
        sync_dialog
        Updater.check_for_update { |res| send_update_info(res) }
      end

      add_cb(dialog, 'set_tab') { |_ctx, tab_val| switch_tab(tab_val) }
      add_cb(dialog, 'set_pick_mode') { |_ctx, pm| @pick_mode = pm.to_s == 'edge' ? 'edge' : 'loop' }

      add_cb(dialog, 'preview_bend') do |_ctx, ang_val, seg_val, plane_val|
        @bend_angle = ang_val.to_f.clamp(-360.0, 360.0) if ang_val.is_a?(Numeric)
        @bend_segments = seg_val.to_i.clamp(2, 48) if seg_val.is_a?(Numeric)
        @bend_plane = plane_val.to_s if %w[xy xz yx yz].include?(plane_val.to_s)
        update_status_text
        @model.active_view.invalidate
      end

      add_cb(dialog, 'apply_bend') do |_ctx, ang_val, seg_val, plane_val, coalesce|
        @bend_angle = ang_val.to_f.clamp(-360.0, 360.0) if ang_val.is_a?(Numeric)
        @bend_segments = seg_val.to_i.clamp(2, 48) if seg_val.is_a?(Numeric)
        @bend_plane = plane_val.to_s if %w[xy xz yx yz].include?(plane_val.to_s)
        execute_bend_apply(!!coalesce)
      end

      add_cb(dialog, 'set_dim_view') do |_ctx, view_val|
        @dim_view = view_val.to_s if %w[front side top 3d].include?(view_val.to_s)
        DimGeometry.set_parallel_view(@dim_view, @dim_targets, @dim_edit_group)
        if @mode == :edit && @dim_edit_group && @dim_edit_group.valid?
          execute_dim_apply(true)
        else
          sync_dialog
          @model.active_view.invalidate
        end
      end

      add_cb(dialog, 'set_dim_whole_obj') do |_ctx, flag|
        @dim_whole_obj = !!flag
        sync_dialog
      end

      add_cb(dialog, 'dim_auto_offset') do |_ctx|
        if @dim_plan
          @dim_offset_inch = DimGeometry.recommended_offset_inch(@dim_plan)
          if @mode == :edit && @dim_edit_group && @dim_edit_group.valid?
            execute_dim_apply(true)
          else
            sync_dialog
            update_status_text
            @model.active_view.invalidate
          end
        end
      end

      add_cb(dialog, 'clear_all_dims') do |_ctx|
        @op_started = false
        @model.start_operation('Hapus Semua EXD Dimensi', true)
        @op_started = true
        removed = DimGeometry.erase_all_exd_dims(@model.active_entities)
        @model.commit_operation
        @op_started = false
        clear_targets if @mode == :edit
        show_dialog_message(removed > 0 ? "#{removed} dimensi EXD dihapus." : 'Tidak ada dimensi EXD di konteks aktif.', false)
        @model.active_view.invalidate
      rescue StandardError => err
        @model.abort_operation if @op_started
        @op_started = false
        show_dialog_message(err.message, true)
      end

      add_cb(dialog, 'add_dim_scene') do |_ctx|
        default_name = "EXD #{@dim_view.to_s.upcase} #{@model.pages.size + 1}"
        res = UI.inputbox(['Nama Scene:'], [default_name], 'Simpan Scene Dimensi (EXD)')
        if res && !res[0].to_s.strip.empty?
          name = res[0].to_s.strip
          @model.start_operation('Tambah Scene Dimensi EXD', true)
          page = @model.pages.add(name)
          @model.commit_operation
          show_dialog_message("Scene \"#{page ? page.name : name}\" berhasil disimpan!", false)
        end
      end

      add_cb(dialog, 'preview_dim') do |_ctx, mode_val, view_val, off_val, sx, sy, sz, plc, flip, suf, unit_val, step_val|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        prev_mode = @dim_mode
        @dim_mode = mode_val.to_s if %w[total chain edges].include?(mode_val.to_s)
        @dim_view = view_val.to_s if %w[front side top 3d].include?(view_val.to_s)
        @dim_step = step_val.to_f if step_val.is_a?(Numeric) && step_val > 0
        @dim_offset_inch = to_inch(off_val, @unit) if off_val.is_a?(Numeric) && off_val > 0
        @dim_show_x = !!sx
        @dim_show_y = !!sy
        @dim_show_z = !!sz
        @dim_placement = plc.to_s == 'top' ? 'top' : 'bottom'
        @dim_flip_side = !!flip
        @dim_show_suffix = !!suf
        if @mode == :create && ((prev_mode == 'edges') != (@dim_mode == 'edges'))
          clear_targets
        else
          sync_dialog
          update_status_text
          @model.active_view.invalidate
        end
      end

      add_cb(dialog, 'update_guides') do |_ctx, json_str|
        opts = JSON.parse(json_str.to_s) rescue {}
        CompositionGuides.update_state(opts)
        sync_dialog
      end

      add_cb(dialog, 'reset_guides') do |_ctx|
        CompositionGuides.reset_all
        sync_dialog
        show_dialog_message('Semua panduan komposisi & rasio kamera dimatikan.', false)
      end

      add_cb(dialog, 'add_guides_scene') do |_ctx|
        name = CompositionGuides.add_named_scene
        show_dialog_message("Scene \"#{name}\" berhasil disimpan!", false) if name
      end

      add_cb(dialog, 'apply_dim') do |_ctx, mode_val, view_val, off_val, sx, sy, sz, plc, flip, suf, unit_val, step_val, coalesce|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        @dim_mode = mode_val.to_s if %w[total chain edges].include?(mode_val.to_s)
        @dim_view = view_val.to_s if %w[front side top 3d].include?(view_val.to_s)
        @dim_step = step_val.to_f if step_val.is_a?(Numeric) && step_val > 0
        @dim_offset_inch = to_inch(off_val, @unit) if off_val.is_a?(Numeric) && off_val > 0
        @dim_show_x = !!sx
        @dim_show_y = !!sy
        @dim_show_z = !!sz
        @dim_placement = plc.to_s == 'top' ? 'top' : 'bottom'
        @dim_flip_side = !!flip
        @dim_show_suffix = !!suf
        execute_dim_apply(!!coalesce)
      end

      add_cb(dialog, 'install_update') do |_ctx, rbz_url|
        Updater.download_and_install(rbz_url.to_s) do |ok, msg|
          if @dialog && @dialog_ready
            @dialog.execute_script("onUpdateInstallResult(#{ok ? 'true' : 'false'}, #{msg.to_json})")
          end
        end
      end

      add_cb(dialog, 'one_click_update') do |_ctx|
        Updater.one_click_update do |res|
          if @dialog && @dialog_ready
            payload = {
              stage: res[:stage].to_s,
              ok: !!res[:ok],
              current: res[:current] || Updater.current_version,
              latest: res[:latest],
              message: res[:message].to_s
            }
            @dialog.execute_script("onOneClickUpdateStage(#{payload.to_json})")
          end
        end
      end

      add_cb(dialog, 'set_jpp_options') do |_ctx, jmode, fin, bord, vax, mgrp, surf|
        @jpp_mode = jmode.to_s if %w[joint vector normal follow].include?(jmode.to_s)
        @jpp_finishing = fin.to_s if %w[thicken offset].include?(fin.to_s)
        @jpp_borders = bord.to_s if %w[contour grid none].include?(bord.to_s)
        @jpp_vec_axis = vax.to_s if %w[auto z x y].include?(vax.to_s)
        @jpp_make_group = !!mgrp
        @jpp_surface_mode = !!surf
        @model.active_view.invalidate
      end

      add_cb(dialog, 'pick_vector_file') { |_ctx| pick_vector_file }
      add_cb(dialog, 'drop_vector_file') { |_ctx, fname, data_url| handle_dropped_vector_file(fname, data_url) }

      add_cb(dialog, 'reload_vector_page') do |_ctx, page_val, csegs_val|
        next unless @vec_path && File.exist?(@vec_path)

        load_vector_from_path(@vec_path, page_val.to_i, csegs_val.to_i.clamp(3, 24), reset_width: false)
      end

      add_cb(dialog, 'reload_raster_options') do |_ctx, thr_val, inv_val, csegs_val|
        next unless @vec_path && File.exist?(@vec_path)

        thr = thr_val.to_i.clamp(5, 250)
        inv = !!inv_val
        segs = csegs_val.to_i.clamp(3, 24)
        load_vector_from_path(@vec_path, @vec_page, segs, reset_width: false, threshold: thr, invert: inv)
      end

      add_cb(dialog, 'preview_vector') do |_ctx, width_val, ext_val, stroke_val, mode3d, csegs, unit_val|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        @vec_width_inch = to_inch(width_val, @unit) if width_val.is_a?(Numeric) && width_val > 0
        @vec_extrude_inch = to_inch(ext_val, @unit) if ext_val.is_a?(Numeric)
        @vec_stroke_inch = to_inch(stroke_val, @unit) if stroke_val.is_a?(Numeric) && stroke_val > 0
        @vec_mode_3d = mode3d.to_s if %w[extrude stroke_3d faces_2d lines_2d].include?(mode3d.to_s)
        @vec_curve_segs = csegs.to_i.clamp(3, 24) if csegs.is_a?(Numeric)
        update_status_text
        @model.active_view.invalidate
      end

      add_cb(dialog, 'apply_vector') do |_ctx, width_val, ext_val, stroke_val, mode3d, csegs, unit_val, coalesce|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        @vec_width_inch = to_inch(width_val, @unit) if width_val.is_a?(Numeric) && width_val > 0
        @vec_extrude_inch = to_inch(ext_val, @unit) if ext_val.is_a?(Numeric)
        @vec_stroke_inch = to_inch(stroke_val, @unit) if stroke_val.is_a?(Numeric) && stroke_val > 0
        @vec_mode_3d = mode3d.to_s if %w[extrude stroke_3d faces_2d lines_2d].include?(mode3d.to_s)
        new_segs = csegs.to_i.clamp(3, 24)
        if @vec_path && File.exist?(@vec_path) && new_segs != @vec_curve_segs
          @vec_curve_segs = new_segs
          @vec_parsed = VectorGeometry.load_file(@vec_path, @vec_page, @vec_curve_segs, threshold: @vec_threshold, invert: @vec_invert) rescue @vec_parsed
        end
        execute_vector_apply(!!coalesce)
      end

      add_cb(dialog, 'preview') do |_ctx, val, seg_val, style_val, unit_val|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        if @tab == 'jpp'
          @jpp_dist_inch = to_inch(val, @unit) if val.is_a?(Numeric)
        else
          @radius_inch = to_inch(val, @unit) if val.is_a?(Numeric) && val > 0
          max_s = @tab == 'bevel' ? 32 : 64
          @segments = seg_val.to_i.clamp(2, max_s) if seg_val.is_a?(Numeric)
          @style = style_val.to_s if %w[fillet chamfer cove].include?(style_val.to_s)
        end
        update_status_text
        @model.active_view.invalidate
      end

      add_cb(dialog, 'apply') do |_ctx, val, seg_val, style_val, unit_val, coalesce|
        @unit = unit_val.to_s if UNIT_TO_INCH.key?(unit_val.to_s)
        v_inch = to_inch(val, @unit)
        max_s = @tab == 'bevel' ? 32 : 64
        seg = seg_val.to_i.clamp(2, max_s)
        sty = style_val.to_s
        execute_apply(v_inch, seg, sty, !!coalesce)
      end

      add_cb(dialog, 'restore') { |_ctx| execute_restore }
      add_cb(dialog, 'clear') { |_ctx| clear_targets; @model.active_view.invalidate }

      dialog.set_on_closed do
        next if @closing_dialog

        @dialog = nil
        @dialog_ready = false
        EXDPowerBar.forget_tool(self) if EXDPowerBar.respond_to?(:forget_tool)
        if @tool_active && @model && @model.valid?
          @model.select_tool(nil)
        end
      end

      dialog.show
    end

    def close_dialog_safely
      return unless @dialog

      @closing_dialog = true
      @dialog.close if @dialog.visible?
      @dialog = nil
      @dialog_ready = false
    ensure
      @closing_dialog = false
    end

    def send_update_info(res)
      return unless @dialog && @dialog_ready

      payload = {
        status: res[:status].to_s,
        current: res[:current] || Updater.current_version,
        latest: res[:latest],
        rbzUrl: res[:rbz_url],
        notes: res[:notes],
        error: res[:error],
        updateUrl: Updater.update_url
      }
      @dialog.execute_script("onUpdateInfo(#{payload.to_json})")
    end

    def execute_dim_apply(allow_coalesce)
      raise 'Klik objek (Group/Component/Face) atau Edge terlebih dahulu.' unless @dim_plan

      active = @model.active_entities
      if @mode == :create
        @op_started = false
        @model.start_operation('EXD Dimensi', true)
        @op_started = true
        grp = DimGeometry.apply_dimensions(
          active, @dim_plan, @dim_offset_inch, @dim_show_x, @dim_show_y, @dim_show_z, @dim_placement,
          dim_mode: @dim_mode, dim_view: @dim_view, flip_side: @dim_flip_side, show_suffix: @dim_show_suffix,
          unit: @unit, dim_step: @dim_step
        )
        @model.commit_operation
        @op_started = false

        did = grp.get_attribute(DimGeometry::DICT_ENTITY, 'dim_id')
        @coalesce_key = [:dim, did]
        enter_dim_edit(did, grp)
        show_dialog_message('Dimensi berhasil dipasang! Offset & opsi masih bisa diubah modular.', false)
      elsif @mode == :edit && @dim_edit_group && @dim_edit_group.valid?
        coalesce = allow_coalesce && (@coalesce_key == [:dim, @dim_edit_id])
        @op_started = false
        @model.start_operation('Update EXD Dimensi', true, false, coalesce)
        @op_started = true
        grp = DimGeometry.apply_dimensions(
          active, @dim_plan, @dim_offset_inch, @dim_show_x, @dim_show_y, @dim_show_z, @dim_placement,
          dim_mode: @dim_mode, dim_view: @dim_view, flip_side: @dim_flip_side, show_suffix: @dim_show_suffix,
          unit: @unit, dim_step: @dim_step,
          existing_dim_id: @dim_edit_id, existing_group: @dim_edit_group
        )
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:dim, @dim_edit_id]
        enter_dim_edit(@dim_edit_id, grp)
        show_dialog_message('Dimensi diperbarui!', false)
      else
        raise 'Pilih objek atau Group EXD Dimensi terlebih dahulu.'
      end
      @model.active_view.invalidate
    rescue StandardError => err
      @model.abort_operation if @op_started
      @op_started = false
      show_dialog_message(err.message, true)
      @model.active_view.invalidate
    end

    def execute_bend_apply(allow_coalesce)
      raise 'Klik objek Group atau Component terlebih dahulu.' unless @bend_target && @bend_target.valid?
      raise 'Sudut lengkungan tidak boleh 0°.' if @bend_angle.abs < BendGeometry::MIN_ANGLE

      active = @model.active_entities
      if @mode == :create
        @op_started = false
        @model.start_operation('EXD Bend', true)
        @op_started = true
        bid = BendGeometry.apply_bend(active, @bend_target, @bend_angle, @bend_segments, @bend_plane)
        @model.commit_operation
        @op_started = false

        @model.selection.clear
        @coalesce_key = [:bend, bid]
        enter_bend_edit(bid, @bend_target)
        show_dialog_message("Objek dibengkokkan #{@bend_angle.round(1)}° (bisa diubah lagi).", false)
      elsif @mode == :edit && @bend_edit_id
        coalesce = allow_coalesce && (@coalesce_key == [:bend, @bend_edit_id])
        @op_started = false
        @model.start_operation('Update EXD Bend', true, false, coalesce)
        @op_started = true
        bid = BendGeometry.apply_bend(active, @bend_target, @bend_angle, @bend_segments, @bend_plane, existing_bend_id: @bend_edit_id)
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:bend, bid]
        enter_bend_edit(bid, @bend_target)
        show_dialog_message('Nilai Bend diperbarui!', false)
      else
        raise 'Pilih Group atau Component untuk dibengkokkan.'
      end
      @model.active_view.invalidate
    rescue StandardError => err
      @model.abort_operation if @op_started
      @op_started = false
      show_dialog_message(err.message, true)
      @model.active_view.invalidate
    end

    def execute_vector_apply(allow_coalesce)
      raise 'Pilih atau tarik file SVG, PDF, AI, PNG, atau JPG terlebih dahulu.' unless @vec_parsed

      active = @model.active_entities
      if @mode == :create
        @op_started = false
        @model.start_operation('EXD Vector 3D', true)
        @op_started = true
        grp = VectorGeometry.build_group(active, @vec_parsed, @vec_width_inch, @vec_extrude_inch, @vec_stroke_inch, @vec_mode_3d)
        if @vec_origin != Geom::Point3d.new(0, 0, 0)
          grp.transform!(Geom::Transformation.translation(@vec_origin - Geom::Point3d.new(0, 0, 0)))
        end
        @model.commit_operation
        @op_started = false

        vid = grp.get_attribute(VectorGeometry::DICT_ENTITY, 'vec_id')
        @coalesce_key = [:vector, vid]
        enter_vector_edit(vid, grp)
        show_dialog_message('Objek 3D berhasil dibuat dari vektor! Nilai masih bisa diubah-ubah.', false)
      elsif @mode == :edit && @vec_edit_group && @vec_edit_group.valid?
        coalesce = allow_coalesce && (@coalesce_key == [:vector, @vec_edit_id])
        @op_started = false
        @model.start_operation('Update Dwiki Vector 3D', true, false, coalesce)
        @op_started = true
        grp = VectorGeometry.build_group(active, @vec_parsed, @vec_width_inch, @vec_extrude_inch, @vec_stroke_inch, @vec_mode_3d,
                                         existing_vec_id: @vec_edit_id, existing_group: @vec_edit_group)
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:vector, @vec_edit_id]
        enter_vector_edit(@vec_edit_id, grp)
        show_dialog_message('Objek Vector 3D diperbarui!', false)
      else
        raise 'Grup Vector 3D tidak ditemukan. Klik Pilih File untuk membuat baru.'
      end
      @model.active_view.invalidate
    rescue StandardError => err
      @model.abort_operation if @op_started
      @op_started = false
      show_dialog_message(err.message, true)
      @model.active_view.invalidate
    end

    def execute_apply(v_inch, seg, sty, allow_coalesce)
      active = @model.active_entities
      if @tab == 'jpp'
        @jpp_dist_inch = v_inch
        apply_jpp(active, v_inch, allow_coalesce)
      elsif @tab == 'round'
        @radius_inch = v_inch
        @segments = seg
        @style = sty
        apply_round(active, v_inch, seg, sty, allow_coalesce)
      else
        @radius_inch = v_inch
        @segments = seg
        @style = sty
        apply_bevel(active, v_inch, seg, sty, allow_coalesce)
      end
      @model.active_view.invalidate
    rescue StandardError => err
      @model.abort_operation if @op_started
      @op_started = false
      show_dialog_message(err.message, true)
      @model.active_view.invalidate
    end

    def apply_round(active, r_inch, seg, sty, allow_coalesce)
      if @mode == :create
        raise 'Klik garis edge sudut pada model terlebih dahulu.' if @round_targets.empty?

        @op_started = false
        @model.start_operation('EXD Round Corner', true)
        @op_started = true
        new_ids = @round_targets.map do |info|
          fresh = if info[:kind] == :edge_3d
                    raise 'Salah satu edge tidak lagi valid.' unless info[:edge].valid?

                    RoundGeometry.analyze_edge_3d(info[:edge]) || raise('Geometri edge berubah.')
                  else
                    raise 'Salah satu sudut tidak lagi valid.' unless info[:vertex].valid?

                    RoundGeometry.analyze_corner_2d(info[:vertex]) || raise('Geometri sudut berubah.')
                  end
          RoundGeometry.apply_curve(active, fresh, r_inch, seg, sty)
        end
        @model.commit_operation
        @op_started = false

        @model.selection.clear
        @coalesce_key = [:round, new_ids]
        enter_round_edit(new_ids)
        show_dialog_message("Berhasil! #{new_ids.size} sudut dilengkungkan (bisa diubah lagi).", false)
      elsif @mode == :edit
        raise 'Tidak ada curve aktif untuk diubah.' if @round_edit_ids.empty?

        coalesce = allow_coalesce && (@coalesce_key == [:round, @round_edit_ids])
        @op_started = false
        @model.start_operation('Update EXD Round', true, false, coalesce)
        @op_started = true
        updated = @round_edit_ids.map { |cid| RoundGeometry.update_curve(active, cid, r_inch, seg, sty) }
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:round, updated]
        enter_round_edit(updated)
        show_dialog_message('Nilai Round diperbarui!', false)
      else
        raise 'Klik garis edge sudut pada model terlebih dahulu.'
      end
    end

    def apply_bevel(active, r_inch, seg, sty, allow_coalesce)
      if @mode == :create
        raise 'Pilih edge, loop kurva, atau face terlebih dahulu.' unless @bevel_plan && !@bevel_edges.empty?

        fresh_plan = BevelGeometry.analyze_selection(@bevel_edges)
        raise 'Geometri edge yang dipilih tidak lagi valid.' unless fresh_plan

        @op_started = false
        @model.start_operation('EXD Round Bevel', true)
        @op_started = true
        bid = BevelGeometry.apply_bevel(active, fresh_plan, r_inch, seg, sty)
        @model.commit_operation
        @op_started = false

        @model.selection.clear
        @coalesce_key = [:bevel, [bid]]
        enter_bevel_edit([bid])
        show_dialog_message("Berhasil! #{fresh_plan[:edges].size} edge dibevel (bisa diubah lagi).", false)
      elsif @mode == :edit
        raise 'Tidak ada bevel aktif untuk diubah.' if @bevel_edit_ids.empty?

        coalesce = allow_coalesce && (@coalesce_key == [:bevel, @bevel_edit_ids])
        @op_started = false
        @model.start_operation('Update EXD Bevel', true, false, coalesce)
        @op_started = true
        updated = @bevel_edit_ids.map { |bid| BevelGeometry.update_bevel(active, bid, r_inch, seg, sty) }
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:bevel, updated]
        enter_bevel_edit(updated)
        show_dialog_message('Nilai Bevel diperbarui!', false)
      else
        raise 'Pilih edge, loop kurva, atau face terlebih dahulu.'
      end
    end

    def apply_jpp(active, d_inch, allow_coalesce)
      if @mode == :create
        raise 'Pilih minimal 1 face atau permukaan lengkung terlebih dahulu.' unless @jpp_plan && !@jpp_faces.empty?

        fresh_plan = JppGeometry.analyze_faces(@jpp_faces)
        raise 'Permukaan yang dipilih tidak lagi valid.' unless fresh_plan

        @op_started = false
        @model.start_operation('EXD Joint Push Pull', true)
        @op_started = true
        jid = JppGeometry.apply_jpp(active, fresh_plan, d_inch, @jpp_mode, @jpp_finishing, @jpp_borders, @jpp_vec_axis, @jpp_make_group)
        @model.commit_operation
        @op_started = false

        @model.selection.clear
        @coalesce_key = [:jpp, [jid]]
        enter_jpp_edit([jid])
        show_dialog_message("Berhasil! #{fresh_plan[:faces].size} face di-Joint Push Pull (bisa diubah lagi).", false)
      elsif @mode == :edit
        raise 'Tidak ada hasil JPP aktif untuk diubah.' if @jpp_edit_ids.empty?

        coalesce = allow_coalesce && (@coalesce_key == [:jpp, @jpp_edit_ids])
        @op_started = false
        @model.start_operation('Update EXD JPP', true, false, coalesce)
        @op_started = true
        updated = @jpp_edit_ids.map do |jid|
          JppGeometry.update_jpp(active, jid, d_inch, @jpp_mode, @jpp_finishing, @jpp_borders, @jpp_vec_axis, @jpp_make_group)
        end
        @model.commit_operation
        @op_started = false

        @coalesce_key = [:jpp, updated]
        enter_jpp_edit(updated)
        show_dialog_message('Nilai Joint Push Pull diperbarui!', false)
      else
        raise 'Pilih face atau permukaan terlebih dahulu.'
      end
    end

    def execute_restore
      return unless @mode == :edit

      active = @model.active_entities
      if @tab == 'vector' && @vec_edit_group && @vec_edit_group.valid?
        @op_started = false
        @model.start_operation('Hapus Vector 3D', true)
        @op_started = true
        active.erase_entities(@vec_edit_group)
        dict = active.parent.attribute_dictionary(VectorGeometry::DICT_STORE, false)
        dict.delete_key(@vec_edit_id) if dict && @vec_edit_id
        @model.commit_operation
        @op_started = false

        @coalesce_key = nil
        @vec_edit_id = nil
        @vec_edit_group = nil
        @mode = @vec_parsed ? :create : :pick
        sync_dialog
        show_dialog_message('Objek Vector 3D dihapus (file masih siap dibuat ulang).', false)
      elsif @tab == 'round' && !@round_edit_ids.empty?
        @op_started = false
        @model.start_operation('Reset EXD Round', true)
        @op_started = true
        restored = []
        @round_edit_ids.each do |cid|
          res = RoundGeometry.restore_curve(active, cid)
          if res[:kind] == :edge_3d && res[:edge] && res[:edge].valid?
            info = RoundGeometry.analyze_edge_3d(res[:edge])
            restored << info if info
          elsif res[:kind] == :corner_2d && res[:vertex] && res[:vertex].valid?
            info = RoundGeometry.analyze_corner_2d(res[:vertex])
            restored << info if info
          end
        end
        @model.commit_operation
        @op_started = false

        @coalesce_key = nil
        restored.empty? ? clear_targets : enter_round_create(restored, auto_radius: false)
        show_dialog_message('Sudut dikembalikan ke bentuk tajam.', false)
      elsif @tab == 'bevel' && !@bevel_edit_ids.empty?
        @op_started = false
        @model.start_operation('Reset EXD Bevel', true)
        @op_started = true
        restored_edges = @bevel_edit_ids.flat_map { |bid| BevelGeometry.restore_bevel(active, bid) }.uniq.select(&:valid?)
        @model.commit_operation
        @op_started = false

        @coalesce_key = nil
        restored_edges.empty? ? clear_targets : set_bevel_edges(restored_edges, auto_radius: false)
        show_dialog_message('Tepi dikembalikan ke sudut tajam.', false)
      elsif @tab == 'jpp' && !@jpp_edit_ids.empty?
        @op_started = false
        @model.start_operation('Reset EXD JPP', true)
        @op_started = true
        restored_faces = @jpp_edit_ids.flat_map { |jid| JppGeometry.restore_jpp(active, jid) }.uniq.select(&:valid?)
        @model.commit_operation
        @op_started = false

        @coalesce_key = nil
        restored_faces.empty? ? clear_targets : set_jpp_faces(restored_faces)
        show_dialog_message('Permukaan dikembalikan ke bentuk semula.', false)
      elsif @tab == 'bend' && @bend_edit_id && @bend_target && @bend_target.valid?
        @op_started = false
        @model.start_operation('Reset EXD Bend', true)
        @op_started = true
        ent = BendGeometry.restore_bend(active, @bend_target, @bend_edit_id)
        @model.commit_operation
        @op_started = false

        @coalesce_key = nil
        set_bend_target(ent)
        show_dialog_message('Objek dikembalikan ke bentuk lurus semula.', false)
      elsif @tab == 'dim' && @dim_edit_group && @dim_edit_group.valid?
        @op_started = false
        @model.start_operation('Hapus EXD Dimensi', true)
        @op_started = true
        if @dim_edit_group.respond_to?(:erase!)
          @dim_edit_group.erase!
        else
          active.erase_entities(@dim_edit_group)
        end
        dict = active.parent.attribute_dictionary(DimGeometry::DICT_STORE, false)
        dict.delete_key(@dim_edit_id) if dict && @dim_edit_id
        @model.commit_operation
        @op_started = false

        clear_targets
        show_dialog_message('Grup dimensi berhasil dihapus.', false)
      end

      @model.active_view.invalidate
    rescue StandardError => err
      @model.abort_operation if @op_started
      @op_started = false
      show_dialog_message(err.message, true)
    end

    def show_dialog_message(msg, is_error)
      return unless @dialog && @dialog_ready

      @dialog.execute_script("setStatus(#{msg.to_json}, #{is_error ? 'true' : 'false'})")
    end

    def build_svg_preview_paths(parsed)
      return [] unless parsed && !parsed[:paths].empty?

      w = parsed[:width_mm]
      h = parsed[:height_mm]
      return [] if w <= 1.0e-6 && h <= 1.0e-6

      scale = [280.0 / [w, 1.0].max, 76.0 / [h, 1.0].max].min
      ox = (320.0 - w * scale) / 2.0
      oy = (92.0 - h * scale) / 2.0

      # Downsample paths if huge so UI stays instantaneous
      parsed[:paths].first(300).map do |p|
        pts = p[:pts]
        step = pts.size > 80 ? (pts.size / 60.0).ceil : 1
        d = []
        pts.each_with_index do |pt, idx|
          next if idx > 0 && idx < pts.size - 1 && (idx % step != 0)

          sx = (ox + pt[0] * scale).round(1)
          sy = (oy + (h - pt[1]) * scale).round(1)
          d << (idx == 0 ? "M#{sx} #{sy}" : "L#{sx} #{sy}")
        end
        d << 'Z' if p[:closed]
        { d: d.join(' '), closed: p[:closed] }
      end
    end

    def sync_dialog
      return unless @dialog && @dialog_ready

      if @tab == 'round'
        edit_rec = (@mode == :edit && !@round_edit_ids.empty?) ? RoundGeometry.fetch_record(@model.active_entities, @round_edit_ids.first) : nil
        max_r_inch = if @mode == :edit
                       @round_edit_ids.map do |cid|
                         r = RoundGeometry.fetch_record(@model.active_entities, cid)
                         r && r['max_radius'] ? r['max_radius'].to_f : nil
                       end.compact.min
                     else
                       round_max_radius
                     end
        payload = {
          tab: 'round',
          mode: @mode.to_s,
          unit: @unit,
          radius: to_unit(@radius_inch).round(4),
          segments: @segments,
          style: @style,
          pickMode: @pick_mode,
          count: @mode == :edit ? @round_edit_ids.size : @round_targets.size,
          maxRadius: max_r_inch ? to_unit(max_r_inch).round(4) : nil,
          angleDeg: @round_targets.first ? @round_targets.first[:angle_deg] : (edit_rec && edit_rec['angle_deg']),
          convex: @round_targets.first ? @round_targets.first[:convex] : (edit_rec && edit_rec['convex']),
          hint: @hint
        }
      elsif @tab == 'bevel'
        max_r_inch = if @mode == :edit && !@bevel_edit_ids.empty?
                       @bevel_edit_ids.map do |bid|
                         r = BevelGeometry.fetch_record(@model.active_entities, bid)
                         r && r['max_radius'] ? r['max_radius'].to_f : nil
                       end.compact.min
                     elsif @bevel_plan
                       @bevel_plan[:max_radius]
                     end
        payload = {
          tab: 'bevel',
          mode: @mode.to_s,
          unit: @unit,
          radius: to_unit(@radius_inch).round(4),
          segments: @segments,
          style: @style,
          pickMode: @pick_mode,
          count: @mode == :edit ? @bevel_edit_ids.size : @bevel_edges.size,
          maxRadius: max_r_inch ? to_unit(max_r_inch).round(4) : nil,
          angleDeg: 90,
          convex: @bevel_plan ? @bevel_plan[:convex_default] : true,
          hint: @hint
        }
      elsif @tab == 'jpp'
        payload = {
          tab: 'jpp',
          mode: @mode.to_s,
          unit: @unit,
          jppDist: to_unit(@jpp_dist_inch).round(4),
          jppMode: @jpp_mode,
          jppFinishing: @jpp_finishing,
          jppBorders: @jpp_borders,
          jppVecAxis: @jpp_vec_axis,
          jppMakeGroup: @jpp_make_group,
          jppSurfaceMode: @jpp_surface_mode,
          count: @mode == :edit ? @jpp_edit_ids.size : @jpp_faces.size,
          hint: @hint
        }
      elsif @tab == 'bend'
        target_label = if @bend_target && @bend_target.valid?
                         n = @bend_target.respond_to?(:name) ? @bend_target.name.to_s.strip : ''
                         kind = @bend_target.is_a?(Sketchup::ComponentInstance) ? 'Component' : 'Group'
                         n.empty? ? kind : "#{kind}: #{n}"
                       end
        dims_label = if @bend_plan
                       dx = format_val(@bend_plan[:size_x])
                       dy = format_val(@bend_plan[:size_y])
                       dz = format_val(@bend_plan[:size_z])
                       "#{dx}×#{dy}×#{dz} #{@unit}"
                     end
        payload = {
          tab: 'bend',
          mode: @mode.to_s,
          unit: @unit,
          bendAngle: @bend_angle.round(2),
          bendSegments: @bend_segments,
          bendPlane: @bend_plane,
          bendTargetName: target_label,
          bendDims: dims_label,
          hint: @hint
        }
      elsif @tab == 'dim'
        payload = {
          tab: 'dim',
          mode: @mode.to_s,
          unit: @unit,
          dimMode: @dim_mode,
          dimView: @dim_view,
          dimStep: @dim_step,
          dimWholeObj: @dim_whole_obj,
          dimOffset: to_unit(@dim_offset_inch).round(3),
          dimShowX: @dim_show_x,
          dimShowY: @dim_show_y,
          dimShowZ: @dim_show_z,
          dimPlacement: @dim_placement,
          dimFlipSide: @dim_flip_side,
          dimShowSuffix: @dim_show_suffix,
          dimKind: @dim_plan ? @dim_plan[:kind].to_s : nil,
          dimLabel: @dim_plan ? @dim_plan[:label] : nil,
          dimW: (@dim_plan && @dim_plan[:size_x]) ? DimGeometry.format_dim_number(@dim_plan[:size_x], @unit, @dim_step) : nil,
          dimD: (@dim_plan && @dim_plan[:size_y]) ? DimGeometry.format_dim_number(@dim_plan[:size_y], @unit, @dim_step) : nil,
          dimH: (@dim_plan && @dim_plan[:size_z]) ? DimGeometry.format_dim_number(@dim_plan[:size_z], @unit, @dim_step) : nil,
          dimEdgeTotal: (@dim_plan && @dim_plan[:total_length]) ? DimGeometry.format_dim_number(@dim_plan[:total_length], @unit, @dim_step) : nil,
          dimChainX: (@dim_plan && @dim_plan[:x_ticks]) ? [@dim_plan[:x_ticks].size - 1, 0].max : 0,
          dimChainY: (@dim_plan && @dim_plan[:y_ticks]) ? [@dim_plan[:y_ticks].size - 1, 0].max : 0,
          dimChainZ: (@dim_plan && @dim_plan[:z_ticks]) ? [@dim_plan[:z_ticks].size - 1, 0].max : 0,
          hint: @hint
        }
      elsif @tab == 'guides'
        gs = CompositionGuides.state
        payload = {
          tab: 'guides',
          mode: gs[:enabled] ? 'edit' : 'pick',
          unit: @unit,
          guides: gs,
          overlaySupported: CompositionGuides.overlay_supported?,
          hint: @hint
        }
      else
        payload = {
          tab: 'vector',
          mode: @mode.to_s,
          unit: @unit,
          vecFileName: @vec_path ? File.basename(@vec_path) : nil,
          vecPages: @vec_parsed ? (@vec_parsed[:pages] || 1) : 1,
          vecPage: @vec_page,
          vecPathCount: @vec_parsed ? @vec_parsed[:paths].size : 0,
          vecOrigW: @vec_parsed ? to_unit(to_inch(@vec_parsed[:width_mm], 'mm')).round(2) : nil,
          vecOrigH: @vec_parsed ? to_unit(to_inch(@vec_parsed[:height_mm], 'mm')).round(2) : nil,
          vecWidth: to_unit(@vec_width_inch).round(4),
          vecExtrude: to_unit(@vec_extrude_inch).round(4),
          vecStroke: to_unit(@vec_stroke_inch).round(4),
          vecMode3d: @vec_mode_3d,
          vecCurveSegs: @vec_curve_segs,
          vecIsRaster: !!(@vec_parsed && @vec_parsed[:is_raster]),
          vecThreshold: @vec_threshold,
          vecInvert: @vec_invert,
          vecSvgPreview: build_svg_preview_paths(@vec_parsed),
          hint: @hint
        }
      end

      payload[:appVersion] = Updater.current_version
      payload[:updateUrl] = Updater.update_url
      @dialog.execute_script("syncState(#{payload.to_json})")
    end
  end
end
