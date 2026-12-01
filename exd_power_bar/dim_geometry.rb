require 'sketchup.rb'
require 'json'

module EXDPowerBar
  module DimGeometry
    extend self

    DICT_ENTITY = 'DantaDim'.freeze
    DICT_STORE  = 'DantaDims'.freeze
    MIN_SPAN    = 0.002 # inches (~0.05 mm)
    CHAIN_TOL   = 0.25  # inches (~6 mm merge tolerance for breakdown ticks)

    # Konversi aman ke Float (inci). Length SketchUp -> Float; data lama berupa teks
    # seperti "377.5 cm" diparse dengan String#to_l.
    def num(v)
      return v.to_f if v.is_a?(Numeric) || v.is_a?(Length)

      if v.is_a?(String)
        begin
          return v.to_l.to_f
        rescue StandardError
          return v.to_f
        end
      end
      v.to_f
    rescue StandardError
      0.0
    end

    def num_arr(arr, fallback)
      return fallback unless arr.is_a?(Array)

      arr.map { |v| num(v) }
    end

    def store_record(owner, record)
      owner.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(owner, dim_id)
      raw = owner.get_attribute(DICT_STORE, dim_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    # Kumpulan dimensi lepas (DimensionLinear) di active_entities yang ditandai dim_id yang sama.
    # Pengganti Group lama agar dimensi bisa menempel (associative) ke vertex objek asli.
    class DimSet
      attr_reader :dim_id, :entities

      def initialize(entities, dim_id)
        @entities = entities
        @dim_id = dim_id
      end

      def members
        return [] unless @entities && @entities.respond_to?(:grep)

        @entities.grep(Sketchup::Dimension).select do |d|
          d.valid? && d.get_attribute(DICT_ENTITY, 'dim_id') == @dim_id
        end
      rescue StandardError
        []
      end

      def valid?
        !members.empty?
      end

      def bounds
        bb = Geom::BoundingBox.new
        members.each { |d| bb.add(d.bounds) }
        bb
      end

      def get_attribute(dict, key, default = nil)
        return @dim_id if dict == DICT_ENTITY && key == 'dim_id'

        default
      end

      def erase!
        list = members
        @entities.erase_entities(list) unless list.empty?
      end
    end

    def find_dim_at(entity)
      return nil unless entity && entity.valid?

      dim_id = entity.get_attribute(DICT_ENTITY, 'dim_id')
      return nil unless dim_id.is_a?(String) && !dim_id.empty?

      active = Sketchup.active_model.active_entities
      rec = fetch_record(active.parent, dim_id)
      return nil unless rec

      holder = entity.is_a?(Sketchup::Dimension) ? DimSet.new(active, dim_id) : entity
      { dim_id: dim_id, record: rec, group: holder }
    end

    def set_parallel_view(view_type, targets = [], dim_group = nil)
      model = Sketchup.active_model
      return unless model && model.valid?

      view = model.active_view
      cam = view.camera

      bb = Geom::BoundingBox.new
      ents = targets.select(&:valid?)
      if dim_group && dim_group.valid?
        if dim_group.respond_to?(:members)
          ents.concat(dim_group.members)
        else
          ents << dim_group
        end
      end
      if ents.empty?
        bb = model.bounds
      else
        ents.each { |e| bb.add(e.bounds) if e.respond_to?(:bounds) }
      end

      center = bb.empty? ? Geom::Point3d.new(0, 0, 0) : bb.center
      dist = bb.empty? ? 120.0 : [bb.diagonal * 2.0, 40.0].max

      case view_type.to_s
      when 'front'
        eye = center.offset([0, -dist, 0])
        up = Z_AXIS
        cam.set(eye, center, up)
        cam.perspective = false
      when 'side'
        eye = center.offset([dist, 0, 0])
        up = Z_AXIS
        cam.set(eye, center, up)
        cam.perspective = false
      when 'top'
        eye = center.offset([0, 0, dist])
        up = Y_AXIS
        cam.set(eye, center, up)
        cam.perspective = false
      else # '3d'
        eye = center.offset([dist * 0.7, -dist * 0.75, dist * 0.55])
        up = Z_AXIS
        cam.set(eye, center, up)
        cam.perspective = true
      end

      if !ents.empty?
        view.zoom(ents)
        cam.height = cam.height * 1.24 if !cam.perspective? && cam.respond_to?(:height=) && cam.height > 0.0
      else
        view.zoom_extents
      end
      view.invalidate
    rescue StandardError
      nil
    end

    def recommended_offset_inch(plan)
      return 6.0 unless plan

      span = if plan[:kind] == :edges
               plan[:total_length].to_f
             else
               [plan[:size_x].to_f, plan[:size_y].to_f, plan[:size_z].to_f].max
             end
      return 6.0 if span <= 0.0

      # ~12% of object span, minimum ~50 mm (~2 inch)
      [span * 0.12, 2.0].max
    end

    def erase_all_exd_dims(entities)
      return 0 unless entities && entities.respond_to?(:select)

      targets = entities.select do |e|
        e.valid? &&
          (e.is_a?(Sketchup::Dimension) || e.is_a?(Sketchup::Group)) &&
          e.get_attribute(DICT_ENTITY, 'dim_id').is_a?(String)
      end
      return 0 if targets.empty?

      ids = targets.map { |e| e.get_attribute(DICT_ENTITY, 'dim_id') }.compact.uniq
      entities.erase_entities(targets)
      dict = entities.parent.attribute_dictionary(DICT_STORE, false)
      ids.each { |id| dict.delete_key(id) } if dict
      targets.size
    end

    # Deteksi titik undakan (step ticks) dari face tegak lurus sumbu X/Y/Z
    # untuk objek yang tidak dipecah menjadi sub-group (misal counter/display lepas atau 1 group utuh).
    def collect_face_step_ticks(valid)
      xs = []
      ys = []
      zs = []
      count = 0
      walk = nil
      walk = lambda do |list, tr, depth|
        list.each do |e|
          break if count > 4000
          next unless e.valid?

          if e.is_a?(Sketchup::Face)
            count += 1
            next if e.area < 0.5 # skip tiny bevel slivers

            n = e.normal.transform(tr)
            next if n.length < 1.0e-5

            n.normalize!
            pt = e.vertices.first.position.transform(tr)
            if n.parallel?(X_AXIS)
              xs << pt.x.to_f
            elsif n.parallel?(Y_AXIS)
              ys << pt.y.to_f
            elsif n.parallel?(Z_AXIS)
              zs << pt.z.to_f
            end
          elsif (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) && depth < 4
            walk.call(e.definition.entities.to_a, tr * e.transformation, depth + 1)
          end
        end
      end

      valid.each do |ent|
        if ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)
          walk.call(ent.definition.entities.to_a, ent.transformation, 1)
        elsif ent.is_a?(Sketchup::Face)
          walk.call([ent], Geom::Transformation.new, 0)
        end
      end

      { x: xs, y: ys, z: zs }
    rescue StandardError
      { x: [], y: [], z: [] }
    end

    def collect_child_boxes(ents)
      boxes = []
      if ents.size == 1 && (ents.first.is_a?(Sketchup::Group) || ents.first.is_a?(Sketchup::ComponentInstance))
        parent = ents.first
        tr = parent.transformation
        sub_ents = parent.is_a?(Sketchup::Group) ? parent.entities : parent.definition.entities
        children = sub_ents.select { |e| e.valid? && (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) }
        if children.size >= 2
          children.each do |ch|
            cbb = ch.bounds
            next if cbb.empty?

            wbb = Geom::BoundingBox.new
            (0..7).each { |i| wbb.add(cbb.corner(i).transform(tr)) }
            boxes << wbb
          end
        end
      elsif ents.size >= 2
        ents.each do |ent|
          next unless ent.valid? && ent.respond_to?(:bounds)

          cbb = ent.bounds
          boxes << cbb unless cbb.empty?
        end
      end
      boxes
    end

    def merge_sorted_ticks(vals, min_v, max_v)
      vals = vals.map { |v| num(v) }
      min_v = num(min_v)
      max_v = num(max_v)
      sorted = ([min_v, max_v] + vals).select { |v| v >= min_v - CHAIN_TOL && v <= max_v + CHAIN_TOL }.sort
      merged = []
      sorted.each do |v|
        clamped = v.clamp(min_v, max_v)
        if merged.empty? || (clamped - merged.last).abs > CHAIN_TOL
          merged << clamped
        end
      end
      merged[0] = min_v unless merged.empty?
      merged[-1] = max_v if merged.size >= 2
      merged
    end

    def analyze_bounds_entities(ents)
      valid = ents.select(&:valid?)
      return nil if valid.empty?

      bb = Geom::BoundingBox.new
      valid.each do |ent|
        if ent.respond_to?(:bounds)
          bb.add(ent.bounds)
        elsif ent.is_a?(Sketchup::Edge)
          bb.add(ent.start.position, ent.end.position)
        end
      end
      return nil if bb.empty?

      child_boxes = collect_child_boxes(valid)
      if child_boxes.empty?
        st = collect_face_step_ticks(valid)
        x_t = merge_sorted_ticks(st[:x], bb.min.x, bb.max.x)
        y_t = merge_sorted_ticks(st[:y], bb.min.y, bb.max.y)
        z_t = merge_sorted_ticks(st[:z], bb.min.z, bb.max.z)
        x_ticks = x_t.size <= 8 ? x_t : [bb.min.x, bb.max.x]
        y_ticks = y_t.size <= 8 ? y_t : [bb.min.y, bb.max.y]
        z_ticks = z_t.size <= 8 ? z_t : [bb.min.z, bb.max.z]
      else
        x_raw = child_boxes.flat_map { |b| [b.min.x, b.max.x] }
        y_raw = child_boxes.flat_map { |b| [b.min.y, b.max.y] }
        z_raw = child_boxes.flat_map { |b| [b.min.z, b.max.z] }
        x_ticks = merge_sorted_ticks(x_raw, bb.min.x, bb.max.x)
        y_ticks = merge_sorted_ticks(y_raw, bb.min.y, bb.max.y)
        z_ticks = merge_sorted_ticks(z_raw, bb.min.z, bb.max.z)
      end

      label = if valid.size == 1
                ent = valid.first
                if ent.is_a?(Sketchup::Group)
                  n = ent.name.to_s.strip
                  n.empty? ? 'Group' : "Group: #{n}"
                elsif ent.is_a?(Sketchup::ComponentInstance)
                  n = ent.name.to_s.strip
                  dn = ent.definition.name.to_s.strip
                  lbl = n.empty? ? dn : n
                  lbl.empty? ? 'Component' : "Component: #{lbl}"
                elsif ent.is_a?(Sketchup::Face)
                  'Face'
                else
                  'Objek'
                end
              elsif valid.all? { |e| e.is_a?(Sketchup::Face) || e.is_a?(Sketchup::Edge) }
                "Objek Utuh (#{valid.count { |e| e.is_a?(Sketchup::Face) }} face)"
              else
                "#{valid.size} objek dipilih"
              end

      {
        kind: :bounds,
        entities: valid,
        label: label,
        min: [bb.min.x.to_f, bb.min.y.to_f, bb.min.z.to_f],
        max: [bb.max.x.to_f, bb.max.y.to_f, bb.max.z.to_f],
        size_x: bb.width.to_f,
        size_y: bb.height.to_f,
        size_z: bb.depth.to_f,
        x_ticks: x_ticks.map(&:to_f),
        y_ticks: y_ticks.map(&:to_f),
        z_ticks: z_ticks.map(&:to_f)
      }
    end

    def analyze_edges(edges)
      valid = edges.grep(Sketchup::Edge).uniq.select { |ed| ed.valid? && ed.length > MIN_SPAN }
      return nil if valid.empty?

      segs = valid.map do |ed|
        p0 = ed.start.position
        p1 = ed.end.position
        dir = p1 - p0
        dir.normalize!

        out_vec = if dir.parallel?(Z_AXIS)
                    Geom::Vector3d.new(1, 0, 0)
                  else
                    v = dir.cross(Z_AXIS)
                    v.length > 1.0e-5 ? v.normalize : Geom::Vector3d.new(0, -1, 0)
                  end

        if ed.faces.size == 1 && ed.faces.first.valid?
          fc = ed.faces.first.bounds.center
          mid = Geom::Point3d.linear_combination(0.5, p0, 0.5, p1)
          away = mid - fc
          out_vec.reverse! if away.length > 1.0e-5 && away.dot(out_vec) < 0
        elsif ed.faces.size >= 2
          valid_faces = ed.faces.select(&:valid?)
          if valid_faces.size >= 2
            nsum = valid_faces[0].normal + valid_faces[1].normal
            # Project nsum perpendicular to edge direction
            nsum_perp = Geom::Vector3d.new(
              nsum.x - dir.x * nsum.dot(dir),
              nsum.y - dir.y * nsum.dot(dir),
              nsum.z - dir.z * nsum.dot(dir)
            )
            if nsum_perp.length > 1.0e-4
              out_vec = nsum_perp.normalize
            else
              mid = Geom::Point3d.linear_combination(0.5, p0, 0.5, p1)
              fc_avg = Geom::Point3d.linear_combination(0.5, valid_faces[0].bounds.center, 0.5, valid_faces[1].bounds.center)
              away = mid - fc_avg
              out_vec.reverse! if away.length > 1.0e-5 && away.dot(out_vec) < 0
            end
          end
        end

        {
          p0: [p0.x.to_f, p0.y.to_f, p0.z.to_f],
          p1: [p1.x.to_f, p1.y.to_f, p1.z.to_f],
          out_dir: [out_vec.x.to_f, out_vec.y.to_f, out_vec.z.to_f],
          length: ed.length.to_f
        }
      end

      total_len = segs.inject(0.0) { |acc, s| acc + s[:length] }
      label = segs.size == 1 ? '1 edge dipilih' : "#{segs.size} edge dipilih"

      {
        kind: :edges,
        edges: valid,
        segs: segs,
        label: label,
        total_length: total_len
      }
    end

    MAX_SNAP_VERTS = 20_000
    SNAP_TOL = 0.01 # inch (~0.25 mm)

    # Kumpulkan semua vertex objek target (termasuk di dalam group/component bersarang)
    # beserta InstancePath-nya, dalam koordinat active context.
    def collect_vertices(targets)
      out = []
      seen = {}
      walker = nil
      walker = lambda do |list, tr, path, depth|
        list.each do |e|
          break if out.size >= MAX_SNAP_VERTS
          next unless e.valid?

          if e.is_a?(Sketchup::Edge)
            e.vertices.each do |v|
              key = path.map(&:entityID) + [v.entityID]
              next if seen[key]

              seen[key] = true
              out << { pt: v.position.transform(tr), path: path + [v], edge: e, edge_path: path + [e] }
            end
          elsif e.is_a?(Sketchup::Face)
            walker.call(e.edges, tr, path, depth)
          elsif (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) && depth < 6
            walker.call(e.definition.entities.to_a, tr * e.transformation, path + [e], depth + 1)
          end
        end
      end

      targets.each do |t|
        next unless t.valid?

        if t.is_a?(Sketchup::Group) || t.is_a?(Sketchup::ComponentInstance)
          walker.call(t.definition.entities.to_a, t.transformation, [t], 1)
        else
          walker.call([t], Geom::Transformation.new, [], 0)
        end
      end
      out
    rescue StandardError
      []
    end

    def dotp(pt, d)
      pt.x * d.x + pt.y * d.y + pt.z * d.z
    end

    def perp_key(pt, d)
      s = dotp(pt, d)
      [(pt.x - d.x * s).round(2), (pt.y - d.y * s).round(2), (pt.z - d.z * s).round(2)]
    end

    # Geser titik awal/akhir tiap dimensi ke vertex asli objek yang sejajar sumbu ukur,
    # agar dimensi menempel presisi (seperti Dimension Tool bawaan SketchUp).
    def snap_specs!(specs, verts)
      return specs if verts.nil? || verts.empty?

      specs.each do |sp|
        d = sp[:p1] - sp[:p0]
        next if d.length < MIN_SPAN

        d.normalize!
        s0 = dotp(sp[:p0], d)
        s1 = dotp(sp[:p1], d)

        a_list = verts.select { |v| (dotp(v[:pt], d) - s0).abs < SNAP_TOL }
        next if a_list.empty?

        b_hash = {}
        verts.each do |v|
          next unless (dotp(v[:pt], d) - s1).abs < SNAP_TOL

          b_hash[perp_key(v[:pt], d)] ||= v
        end
        next if b_hash.empty?

        a_list.sort_by! { |v| v[:pt].distance(sp[:p0]) }
        pair = nil
        max_snap_dist = [sp[:offset].length * 0.35, 1.0].max
        a_list.each do |a|
          break if a[:pt].distance(sp[:p0]) > max_snap_dist

          b = b_hash[perp_key(a[:pt], d)]
          if b && b[:pt].distance(sp[:p1]) <= max_snap_dist
            pair = [a, b]
            break
          end
        end
        next unless pair

        a, b = pair
        line_pt = sp[:p0].offset(sp[:offset])
        o = line_pt - a[:pt]
        along = o.dot(d)
        o = Geom::Vector3d.new(o.x - d.x * along, o.y - d.y * along, o.z - d.z * along)
        next if o.length < 0.01

        sp[:p0] = a[:pt].clone
        sp[:p1] = b[:pt].clone
        sp[:offset] = o
        sp[:v0] = a
        sp[:v1] = b
      end
      specs
    end

    def plan_verts(plan)
      return plan[:verts] if plan.key?(:verts)

      src = plan[:kind] == :edges ? (plan[:edges] || []) : (plan[:entities] || [])
      plan[:verts] = collect_vertices(src)
    end

    def build_dim_specs(plan, offset_inch, show_x: true, show_y: true, show_z: true,
                        placement: 'bottom', dim_mode: 'total', dim_view: 'front',
                        flip_side: false, show_suffix: false)
      return [] unless plan

      key = [offset_inch.to_f, show_x, show_y, show_z, placement.to_s, dim_mode.to_s, dim_view.to_s, flip_side, show_suffix]
      cache = plan[:_spec_cache]
      return cache[:specs] if cache && cache[:key] == key

      specs = build_raw_dim_specs(
        plan, offset_inch,
        show_x: show_x, show_y: show_y, show_z: show_z,
        placement: placement, dim_mode: dim_mode, dim_view: dim_view,
        flip_side: flip_side, show_suffix: show_suffix
      )
      snap_specs!(specs, plan_verts(plan))
      plan[:_spec_cache] = { key: key, specs: specs }
      specs
    end

    def build_raw_dim_specs(plan, offset_inch, show_x: true, show_y: true, show_z: true,
                        placement: 'bottom', dim_mode: 'total', dim_view: 'front',
                        flip_side: false, show_suffix: false)
      return [] unless plan

      off = [offset_inch.to_f.abs, 0.2].max
      specs = []

      if plan[:kind] == :bounds
        min_x, min_y, min_z = plan[:min]
        max_x, max_y, max_z = plan[:max]
        is_chain = dim_mode.to_s == 'chain'
        x_ticks = plan[:x_ticks] || [min_x, max_x]
        y_ticks = plan[:y_ticks] || [min_y, max_y]
        z_ticks = plan[:z_ticks] || [min_z, max_z]
        has_x_chain = is_chain && x_ticks.size > 2
        has_y_chain = is_chain && y_ticks.size > 2
        has_z_chain = is_chain && z_ticks.size > 2

        eff_view = dim_view.to_s
        dx = (max_x - min_x).abs
        dy = (max_y - min_y).abs
        dz = (max_z - min_z).abs
        if eff_view == 'front' && dx <= MIN_SPAN && dy > MIN_SPAN && dz > MIN_SPAN
          eff_view = 'side'
        elsif eff_view == 'side' && dy <= MIN_SPAN && dx > MIN_SPAN && dz > MIN_SPAN
          eff_view = 'front'
        elsif (eff_view == 'front' || eff_view == 'side') && dz <= MIN_SPAN && dx > MIN_SPAN && dy > MIN_SPAN
          eff_view = 'top'
        end

        case eff_view
        when 'front'
          # Flat in XZ plane (y = min_y) for crisp Parallel Front View
          z_bar = placement.to_s == 'top' ? max_z : min_z
          z_dir = placement.to_s == 'top' ? 1.0 : -1.0
          x_side = flip_side ? max_x : min_x
          x_dir = flip_side ? 1.0 : -1.0

          if show_x && (max_x - min_x) > MIN_SPAN
            if has_x_chain
              (0...(x_ticks.size - 1)).each do |i|
                next if (x_ticks[i + 1] - x_ticks[i]) <= MIN_SPAN

                specs << {
                  p0: Geom::Point3d.new(x_ticks[i], min_y, z_bar),
                  p1: Geom::Point3d.new(x_ticks[i + 1], min_y, z_bar),
                  offset: Geom::Vector3d.new(0, 0, z_dir * off),
                  axis: 'chain_x', suffix: nil, length: x_ticks[i + 1] - x_ticks[i]
                }
              end
            end
            tot_off = has_x_chain ? off * 2.1 : off
            specs << {
              p0: Geom::Point3d.new(min_x, min_y, z_bar),
              p1: Geom::Point3d.new(max_x, min_y, z_bar),
              offset: Geom::Vector3d.new(0, 0, z_dir * tot_off),
              axis: 'x', suffix: show_suffix ? 'W' : nil, length: max_x - min_x
            }
          end

          if show_z && (max_z - min_z) > MIN_SPAN
            if has_z_chain
              (0...(z_ticks.size - 1)).each do |i|
                next if (z_ticks[i + 1] - z_ticks[i]) <= MIN_SPAN

                specs << {
                  p0: Geom::Point3d.new(x_side, min_y, z_ticks[i]),
                  p1: Geom::Point3d.new(x_side, min_y, z_ticks[i + 1]),
                  offset: Geom::Vector3d.new(x_dir * off, 0, 0),
                  axis: 'chain_z', suffix: nil, length: z_ticks[i + 1] - z_ticks[i]
                }
              end
            end
            tot_off = has_z_chain ? off * 2.1 : off
            specs << {
              p0: Geom::Point3d.new(x_side, min_y, min_z),
              p1: Geom::Point3d.new(x_side, min_y, max_z),
              offset: Geom::Vector3d.new(x_dir * tot_off, 0, 0),
              axis: 'z', suffix: show_suffix ? 'H' : nil, length: max_z - min_z
            }
          end

        when 'side'
          # Flat in YZ plane (x = max_x) for crisp Parallel Side View
          z_bar = placement.to_s == 'top' ? max_z : min_z
          z_dir = placement.to_s == 'top' ? 1.0 : -1.0
          y_side = flip_side ? min_y : max_y
          y_dir = flip_side ? -1.0 : 1.0

          if show_y && (max_y - min_y) > MIN_SPAN
            if has_y_chain
              (0...(y_ticks.size - 1)).each do |i|
                next if (y_ticks[i + 1] - y_ticks[i]) <= MIN_SPAN

                specs << {
                  p0: Geom::Point3d.new(max_x, y_ticks[i], z_bar),
                  p1: Geom::Point3d.new(max_x, y_ticks[i + 1], z_bar),
                  offset: Geom::Vector3d.new(0, 0, z_dir * off),
                  axis: 'chain_y', suffix: nil, length: y_ticks[i + 1] - y_ticks[i]
                }
              end
            end
            tot_off = has_y_chain ? off * 2.1 : off
            specs << {
              p0: Geom::Point3d.new(max_x, min_y, z_bar),
              p1: Geom::Point3d.new(max_x, max_y, z_bar),
              offset: Geom::Vector3d.new(0, 0, z_dir * tot_off),
              axis: 'y', suffix: show_suffix ? 'D' : nil, length: max_y - min_y
            }
          end

          if show_z && (max_z - min_z) > MIN_SPAN
            if has_z_chain
              (0...(z_ticks.size - 1)).each do |i|
                next if (z_ticks[i + 1] - z_ticks[i]) <= MIN_SPAN

                specs << {
                  p0: Geom::Point3d.new(max_x, y_side, z_ticks[i]),
                  p1: Geom::Point3d.new(max_x, y_side, z_ticks[i + 1]),
                  offset: Geom::Vector3d.new(0, y_dir * off, 0),
                  axis: 'chain_z', suffix: nil, length: z_ticks[i + 1] - z_ticks[i]
                }
              end
            end
            tot_off = has_z_chain ? off * 2.1 : off
            specs << {
              p0: Geom::Point3d.new(max_x, y_side, min_z),
              p1: Geom::Point3d.new(max_x, y_side, max_z),
              offset: Geom::Vector3d.new(0, y_dir * tot_off, 0),
              axis: 'z', suffix: show_suffix ? 'H' : nil, length: max_z - min_z
            }
          end

        else
          # 'top' (XY plane) or '3d' (XY + Z)
          z_ref = (dim_view.to_s == 'top' || placement.to_s == 'top') ? max_z : min_z

          if show_x && has_x_chain
            y_chain = flip_side ? min_y : max_y
            v_chain = Geom::Vector3d.new(0, flip_side ? -off : off, 0)
            (0...(x_ticks.size - 1)).each do |i|
              next if (x_ticks[i + 1] - x_ticks[i]) <= MIN_SPAN

              specs << {
                p0: Geom::Point3d.new(x_ticks[i], y_chain, z_ref),
                p1: Geom::Point3d.new(x_ticks[i + 1], y_chain, z_ref),
                offset: v_chain, axis: 'chain_x', suffix: nil, length: x_ticks[i + 1] - x_ticks[i]
              }
            end
          end

          if show_y && has_y_chain
            x_chain = flip_side ? max_x : min_x
            v_chain = Geom::Vector3d.new(flip_side ? off : -off, 0, 0)
            (0...(y_ticks.size - 1)).each do |i|
              next if (y_ticks[i + 1] - y_ticks[i]) <= MIN_SPAN

              specs << {
                p0: Geom::Point3d.new(x_chain, y_ticks[i], z_ref),
                p1: Geom::Point3d.new(x_chain, y_ticks[i + 1], z_ref),
                offset: v_chain, axis: 'chain_y', suffix: nil, length: y_ticks[i + 1] - y_ticks[i]
              }
            end
          end

          if show_x && (max_x - min_x) > MIN_SPAN
            y_tot = flip_side ? max_y : min_y
            v_tot = Geom::Vector3d.new(0, flip_side ? off : -off, 0)
            specs << {
              p0: Geom::Point3d.new(min_x, y_tot, z_ref),
              p1: Geom::Point3d.new(max_x, y_tot, z_ref),
              offset: v_tot, axis: 'x', suffix: show_suffix ? 'W' : nil, length: max_x - min_x
            }
          end

          if show_y && (max_y - min_y) > MIN_SPAN
            x_tot = flip_side ? min_x : max_x
            v_tot = Geom::Vector3d.new(flip_side ? -off : off, 0, 0)
            specs << {
              p0: Geom::Point3d.new(x_tot, min_y, z_ref),
              p1: Geom::Point3d.new(x_tot, max_y, z_ref),
              offset: v_tot, axis: 'y', suffix: show_suffix ? 'D' : nil, length: max_y - min_y
            }
          end

          if dim_view.to_s != 'top' && show_z && (max_z - min_z) > MIN_SPAN
            x_z = flip_side ? min_x : max_x
            y_z = flip_side ? max_y : min_y
            z_off = has_y_chain ? off * 1.9 : off
            v_z = Geom::Vector3d.new(flip_side ? -z_off : z_off, 0, 0)
            specs << {
              p0: Geom::Point3d.new(x_z, y_z, min_z),
              p1: Geom::Point3d.new(x_z, y_z, max_z),
              offset: v_z, axis: 'z', suffix: show_suffix ? 'H' : nil, length: max_z - min_z
            }
          end
        end
      elsif plan[:kind] == :edges
        (plan[:segs] || []).each do |s|
          p0 = Geom::Point3d.new(*s[:p0])
          p1 = Geom::Point3d.new(*s[:p1])
          ov = Geom::Vector3d.new(*s[:out_dir])
          ov.reverse! if flip_side
          ov.length = off
          specs << { p0: p0, p1: p1, offset: ov, axis: 'edge', suffix: nil, length: s[:length] }
        end
      end

      specs
    end

    def resolve_targets(pids)
      return [] unless pids.is_a?(Array) && !pids.empty?

      model = Sketchup.active_model
      return [] unless model.respond_to?(:find_entity_by_persistent_id)

      found = pids.map { |pid| model.find_entity_by_persistent_id(pid.to_i) }
      return [] if found.any? { |e| e.nil? || !e.valid? }

      found
    rescue StandardError
      []
    end

    def plan_from_record(rec)
      return nil unless rec

      # Utamakan objek asli (via persistent_id) agar ukuran & titik vertex selalu terbaru.
      live = resolve_targets(rec['target_pids'])
      unless live.empty?
        fresh = rec['kind'] == 'edges' ? analyze_edges(live) : analyze_bounds_entities(live)
        if fresh
          fresh[:label] = rec['label'] if rec['label']
          return fresh
        end
      end

      if rec['kind'] == 'edges'
        segs = (rec['segs'] || []).map do |s|
          {
            p0: num_arr(s['p0'], [0.0, 0.0, 0.0]),
            p1: num_arr(s['p1'], [0.0, 0.0, 0.0]),
            out_dir: num_arr(s['out_dir'], [1.0, 0.0, 0.0]),
            length: num(s['length'])
          }
        end
        total_len = segs.inject(0.0) { |acc, s| acc + s[:length] }
        { kind: :edges, segs: segs, label: rec['label'] || "#{segs.size} edge", total_length: total_len }
      else
        min = num_arr(rec['min'], [0.0, 0.0, 0.0])
        max = num_arr(rec['max'], [0.0, 0.0, 0.0])
        {
          kind: :bounds,
          label: rec['label'] || 'Objek',
          min: min,
          max: max,
          size_x: (max[0] - min[0]).abs,
          size_y: (max[1] - min[1]).abs,
          size_z: (max[2] - min[2]).abs,
          x_ticks: num_arr(rec['x_ticks'], [min[0], max[0]]),
          y_ticks: num_arr(rec['y_ticks'], [min[1], max[1]]),
          z_ticks: num_arr(rec['z_ticks'], [min[2], max[2]])
        }
      end
    end

    def format_dim_number(inches, unit, step = 1.0)
      u = %w[mm cm m inch].include?(unit.to_s) ? unit.to_s : 'mm'
      scale = case u
              when 'cm' then 2.54
              when 'm' then 0.0254
              when 'inch' then 1.0
              else 25.4
              end
      val = inches.to_f * scale
      st = step.to_f
      st = 1.0 if st <= 0.0

      rounded = (val / st).round * st
      decimals = if st < 0.05
                   2
                 elsif st < 1.0
                   1
                 else
                   0
                 end
      if decimals == 0
        rounded.round.to_s
      else
        format("%.#{decimals}f", rounded).sub(/\.?0+\z/, '')
      end
    end

    def format_dim_label(inches, unit, suffix = nil, step = 1.0)
      u = %w[mm cm m inch].include?(unit.to_s) ? unit.to_s : 'mm'
      num = format_dim_number(inches, u, step)
      unit_str = u == 'inch' ? '"' : " #{u}"
      base = "#{num}#{unit_str}"
      suffix ? "#{base} #{suffix}" : base
    end

    def apply_dimensions(entities, plan, offset_inch, show_x, show_y, show_z, placement,
                         dim_mode: 'total', dim_view: 'front', flip_side: false, show_suffix: false, unit: 'mm',
                         dim_step: 1.0, existing_dim_id: nil, existing_group: nil)
      specs = build_dim_specs(
        plan, offset_inch,
        show_x: show_x, show_y: show_y, show_z: show_z,
        placement: placement, dim_mode: dim_mode, dim_view: dim_view,
        flip_side: flip_side, show_suffix: show_suffix
      )
      raise 'Tidak ada dimensi yang dapat dibuat (pastikan minimal 1 sumbu dicentang dan ukuran > 0).' if specs.empty?

      dim_id = existing_dim_id || "ddim_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"
      st = dim_step.to_f > 0 ? dim_step.to_f : 1.0

      # Hapus dimensi lama (format baru DimSet atau Group lama) lalu buat ulang.
      if existing_group && existing_group.valid?
        if existing_group.respond_to?(:erase!)
          existing_group.erase!
        else
          entities.erase_entities(existing_group)
        end
      end

      model = Sketchup.active_model
      prefix = model.respond_to?(:active_path) && model.active_path ? model.active_path.to_a : []
      ctx_tr = model.edit_transform

      specs.each do |sp|
        dim = entities.add_dimension_linear(sp[:p0], sp[:p1], sp[:offset])
        next unless dim

        dim.text = format_dim_label(sp[:length], unit, sp[:suffix], st)
        dim.set_attribute(DICT_ENTITY, 'dim_id', dim_id)
        attach_dim_end(dim, :start, sp[:v0], prefix, ctx_tr)
        attach_dim_end(dim, :end, sp[:v1], prefix, ctx_tr)
      end
      holder = DimSet.new(entities, dim_id)

      src = plan[:kind] == :edges ? (plan[:edges] || []) : (plan[:entities] || [])
      pids = src.select { |e| e.valid? && e.respond_to?(:persistent_id) }.map(&:persistent_id)

      rec = {
        'id' => dim_id,
        'kind' => plan[:kind].to_s,
        'label' => plan[:label].to_s,
        'target_pids' => pids,
        'offset' => offset_inch.to_f,
        'show_x' => !!show_x,
        'show_y' => !!show_y,
        'show_z' => !!show_z,
        'placement' => placement.to_s,
        'dim_mode' => dim_mode.to_s,
        'dim_view' => dim_view.to_s,
        'flip_side' => !!flip_side,
        'show_suffix' => !!show_suffix,
        'unit' => unit.to_s,
        'dim_step' => st
      }
      if plan[:kind] == :bounds
        rec['min'] = num_arr(plan[:min], [0.0, 0.0, 0.0])
        rec['max'] = num_arr(plan[:max], [0.0, 0.0, 0.0])
        rec['x_ticks'] = num_arr(plan[:x_ticks], [rec['min'][0], rec['max'][0]])
        rec['y_ticks'] = num_arr(plan[:y_ticks], [rec['min'][1], rec['max'][1]])
        rec['z_ticks'] = num_arr(plan[:z_ticks], [rec['min'][2], rec['max'][2]])
      else
        rec['segs'] = (plan[:segs] || []).map do |s|
          {
            'p0' => num_arr(s[:p0], [0.0, 0.0, 0.0]),
            'p1' => num_arr(s[:p1], [0.0, 0.0, 0.0]),
            'out_dir' => num_arr(s[:out_dir], [1.0, 0.0, 0.0]),
            'length' => num(s[:length])
          }
        end
      end
      store_record(entities.parent, rec)

      holder
    end

    # Tempelkan ujung dimensi ke vertex asli (associative) via InstancePath (SU 2019+).
    # Memastikan titik tidak bergeser (aman saat di dalam Group/Component edit context).
    def attach_dim_end(dim, which, vinfo, prefix, _ctx_tr)
      return unless vinfo && defined?(Sketchup::InstancePath)

      setter = which == :start ? :start_attached_to= : :end_attached_to=
      getter = which == :start ? :start : :end
      return unless dim.respond_to?(setter)

      expected_pt = vinfo[:pt]
      [vinfo[:path], vinfo[:edge_path]].each do |leaf_path|
        next unless leaf_path

        begin
          ipath = Sketchup::InstancePath.new(prefix + leaf_path)
          next if ipath.respond_to?(:valid?) && !ipath.valid?

          dim.public_send(setter, [ipath, expected_pt])
          # Guard: if SketchUp shifted the endpoint due to context transform, revert to exact point
          if dim.respond_to?(getter) && dim.public_send(getter).distance(expected_pt) > 0.05
            dim.public_send(setter, nil) rescue nil
            dim.public_send("#{getter}=", expected_pt) if dim.respond_to?("#{getter}=")
            next
          end
          return
        rescue StandardError
          next
        end
      end
    end
  end
end
