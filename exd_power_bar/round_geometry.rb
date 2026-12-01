require 'sketchup.rb'
require 'json'

module EXDPowerBar
  module RoundGeometry
    extend self

    DICT_ENTITY = 'DantaEdgeCurve'.freeze
    DICT_STORE  = 'DantaEdgeCurves'.freeze
    TOL         = 1.0e-4
    MIN_CHORD   = 0.002 # inches (~0.05 mm), safely above SketchUp 0.001" merge limit

    # Walk along collinear 2-edge vertices on a face boundary to get true available span.
    def collinear_span(start_vertex, first_edge, dir)
      total = 0.0
      curr_v = start_vertex
      curr_e = first_edge
      visited = {}
      while curr_e && !visited[curr_e.object_id]
        visited[curr_e.object_id] = true
        next_v = curr_e.other_vertex(curr_v)
        seg_vec = next_v.position - curr_v.position
        break if seg_vec.length < 1.0e-6
        break if seg_vec.normalize.dot(dir) < 0.99999

        total += curr_e.length
        curr_v = next_v
        break unless curr_v.edges.size == 2

        other_e = (curr_v.edges - [curr_e]).first
        break unless other_e && other_e.faces.sort_by(&:object_id) == curr_e.faces.sort_by(&:object_id)

        curr_e = other_e
      end
      total
    end

    def analyze_edge_3d(edge)
      return nil unless edge && edge.valid? && edge.is_a?(Sketchup::Edge)
      return nil unless edge.faces.size == 2

      f1, f2 = edge.faces
      return nil if f1.normal.cross(f2.normal).length < 1.0e-3

      v0 = edge.start
      v1 = edge.end
      p0 = v0.position
      p1 = v1.position
      edge_vec = p1 - p0
      return nil if edge_vec.length < MIN_CHORD * 2.0

      edge_dir = edge_vec.normalize
      in1 = (edge.reversed_in?(f1) ? edge_dir.cross(f1.normal) : f1.normal.cross(edge_dir)).normalize
      in2 = (edge.reversed_in?(f2) ? edge_dir.cross(f2.normal) : f2.normal.cross(edge_dir)).normalize

      angle = in1.angle_between(in2)
      return nil if angle < 0.02 || angle > Math::PI - 0.02

      half = angle / 2.0
      tan_half = Math.tan(half)

      lp1 = f1.loops.find { |lp| lp.edges.include?(edge) }
      lp2 = f2.loops.find { |lp| lp.edges.include?(edge) }
      return nil unless lp1 && lp2

      e1_0 = (v0.edges & lp1.edges).find { |ed| ed != edge }
      e2_0 = (v0.edges & lp2.edges).find { |ed| ed != edge }
      e1_1 = (v1.edges & lp1.edges).find { |ed| ed != edge }
      e2_1 = (v1.edges & lp2.edges).find { |ed| ed != edge }
      return nil unless e1_0 && e2_0 && e1_1 && e2_1

      u1_0 = (e1_0.other_vertex(v0).position - p0).normalize
      u2_0 = (e2_0.other_vertex(v0).position - p0).normalize
      u1_1 = (e1_1.other_vertex(v1).position - p1).normalize
      u2_1 = (e2_1.other_vertex(v1).position - p1).normalize

      dot1_0 = u1_0.dot(in1)
      dot2_0 = u2_0.dot(in2)
      dot1_1 = u1_1.dot(in1)
      dot2_1 = u2_1.dot(in2)
      return nil if [dot1_0, dot2_0, dot1_1, dot2_1].any? { |d| d <= 1.0e-3 }

      len1_0 = collinear_span(v0, e1_0, u1_0)
      len2_0 = collinear_span(v0, e2_0, u2_0)
      len1_1 = collinear_span(v1, e1_1, u1_1)
      len2_1 = collinear_span(v1, e2_1, u2_1)

      t_max = [len1_0 * dot1_0, len2_0 * dot2_0, len1_1 * dot1_1, len2_1 * dot2_1].min * 0.98
      max_radius = t_max * tan_half
      return nil if max_radius <= MIN_CHORD

      cap0 = ((e1_0.faces & e2_0.faces) - [f1, f2]).first
      cap1 = ((e1_1.faces & e2_1.faces) - [f1, f2]).first

      plane0 = if cap0
                 cap0.plane
               elsif u1_0.cross(u2_0).length > 1.0e-3
                 [p0, u1_0.cross(u2_0).normalize]
               else
                 [p0, edge_dir]
               end

      plane1 = if cap1
                 cap1.plane
               elsif u1_1.cross(u2_1).length > 1.0e-3
                 [p1, u1_1.cross(u2_1).normalize]
               else
                 [p1, edge_dir]
               end

      # Determine convex vs concave reliably even if faces are reversed.
      convex = if cap0
                 probe_dir = (u1_0 + u2_0)
                 probe_len = [e1_0.length, e2_0.length].min * 0.05
                 probe_pt = p0.offset(probe_dir.normalize, [probe_len, 0.01].max)
                 cap0.classify_point(probe_pt) == Sketchup::Face::PointInside
               elsif cap1
                 probe_dir = (u1_1 + u2_1)
                 probe_len = [e1_1.length, e2_1.length].min * 0.05
                 probe_pt = p1.offset(probe_dir.normalize, [probe_len, 0.01].max)
                 cap1.classify_point(probe_pt) == Sketchup::Face::PointInside
               else
                 in1.dot(f2.normal) < 0.0
               end

      {
        kind: :edge_3d,
        edge: edge,
        v0: v0,
        v1: v1,
        p0: p0,
        p1: p1,
        edge_dir: edge_dir,
        edge_length: edge_vec.length,
        f1: f1,
        f2: f2,
        in1: in1,
        in2: in2,
        angle: angle,
        angle_deg: (angle * 180.0 / Math::PI).round(1),
        half: half,
        convex: convex,
        cap0: cap0,
        cap1: cap1,
        plane0: plane0,
        plane1: plane1,
        e1_0: e1_0,
        e2_0: e2_0,
        e1_1: e1_1,
        e2_1: e2_1,
        max_radius: max_radius
      }
    end

    def analyze_corner_2d(vertex)
      return nil unless vertex && vertex.valid? && vertex.is_a?(Sketchup::Vertex)
      return nil unless vertex.edges.size == 2

      e1, e2 = vertex.edges
      return nil unless e1.faces.size == 1 && e2.faces.size == 1 && e1.faces.first == e2.faces.first

      face = e1.faces.first
      p0 = vertex.position
      in1 = (e1.other_vertex(vertex).position - p0).normalize
      in2 = (e2.other_vertex(vertex).position - p0).normalize

      angle = in1.angle_between(in2)
      return nil if angle < 0.02 || angle > Math::PI - 0.02

      half = angle / 2.0
      len1 = collinear_span(vertex, e1, in1)
      len2 = collinear_span(vertex, e2, in2)
      t_max = [len1, len2].min * 0.98
      max_radius = t_max * Math.tan(half)
      return nil if max_radius <= MIN_CHORD

      probe_pt = p0.offset((in1 + in2).normalize, [[e1.length, e2.length].min * 0.05, 0.01].max)
      convex = face.classify_point(probe_pt) == Sketchup::Face::PointInside

      {
        kind: :corner_2d,
        vertex: vertex,
        p0: p0,
        face: face,
        normal: face.normal,
        e1: e1,
        e2: e2,
        in1: in1,
        in2: in2,
        angle: angle,
        angle_deg: (angle * 180.0 / Math::PI).round(1),
        half: half,
        convex: convex,
        max_radius: max_radius
      }
    end

    def compute_curve_points(info, radius, segments, style)
      r = radius.to_f
      raise 'Radius harus lebih besar dari 0.' unless r > MIN_CHORD
      raise "Radius melebihi batas maksimum (#{Sketchup.format_length(info[:max_radius])})." if r > info[:max_radius]

      style = style.to_s
      seg_count = style == 'chamfer' ? 1 : segments.to_i.clamp(2, 64)

      p0 = info[:p0]
      in1 = info[:in1]
      in2 = info[:in2]
      angle = info[:angle]
      half = info[:half]
      t = r / Math.tan(half)

      p_tan1 = p0.offset(in1, t)
      p_tan2 = p0.offset(in2, t)

      cross_pts = case style
                  when 'chamfer'
                    [p_tan1, p_tan2]
                  when 'cove'
                    v_start = p_tan1 - p0
                    v_end = p_tan2 - p0
                    axis = v_start.cross(v_end)
                    raise 'Arah sudut tidak valid untuk lengkungan.' if axis.length < 1.0e-9

                    axis.normalize!
                    (0..seg_count).map do |k|
                      tr = Geom::Transformation.rotation(p0, axis, angle * k.to_f / seg_count)
                      p_tan1.transform(tr)
                    end
                  else # 'fillet'
                    bisec = (in1 + in2).normalize
                    center = p0.offset(bisec, r / Math.sin(half))
                    v_start = p_tan1 - center
                    v_end = p_tan2 - center
                    axis = v_start.cross(v_end)
                    raise 'Radius terlalu kecil untuk membentuk busur.' if axis.length < 1.0e-9

                    axis.normalize!
                    sweep = Math::PI - angle
                    (0..seg_count).map do |k|
                      tr = Geom::Transformation.rotation(center, axis, sweep * k.to_f / seg_count)
                      p_tan1.transform(tr)
                    end
                  end

      if info[:kind] == :edge_3d
        dir = info[:edge_dir]
        bot_pts = cross_pts.map { |pt| Geom.intersect_line_plane([pt, dir], info[:plane0]) }
        top_pts = cross_pts.map { |pt| Geom.intersect_line_plane([pt, dir], info[:plane1]) }
        raise 'Gagal memproyeksikan kurva ke bidang ujung.' if bot_pts.any?(&:nil?) || top_pts.any?(&:nil?)

        (0...(bot_pts.size - 1)).each do |k|
          if bot_pts[k].distance(bot_pts[k + 1]) < MIN_CHORD || top_pts[k].distance(top_pts[k + 1]) < MIN_CHORD
            raise 'Segmen terlalu rapat untuk toleransi SketchUp. Kurangi jumlah segmen atau perbesar radius.'
          end
        end
        bot_pts.each_with_index do |bp, k|
          raise 'Bidang ujung berpotongan / terbalik pada radius ini.' if (top_pts[k] - bp).dot(dir) < MIN_CHORD
        end

        { kind: :edge_3d, bot_pts: bot_pts, top_pts: top_pts, style: style, segments: seg_count }
      else
        (0...(cross_pts.size - 1)).each do |k|
          if cross_pts[k].distance(cross_pts[k + 1]) < MIN_CHORD
            raise 'Segmen terlalu rapat untuk toleransi SketchUp. Kurangi jumlah segmen atau perbesar radius.'
          end
        end
        { kind: :corner_2d, arc_pts: cross_pts, style: style, segments: seg_count }
      end
    end

    def store_record(entities, record)
      owner = entities.parent
      owner.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(entities, curve_id)
      owner = entities.parent
      raw = owner.get_attribute(DICT_STORE, curve_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def delete_record(entities, curve_id)
      owner = entities.parent
      dict = owner.attribute_dictionary(DICT_STORE, false)
      dict.delete_key(curve_id) if dict
    end

    def find_curve_at(entity)
      return nil unless entity && entity.valid?

      curve_id = entity.get_attribute(DICT_ENTITY, 'curve_id')
      return nil unless curve_id.is_a?(String) && !curve_id.empty?

      entities = entity.parent.is_a?(Sketchup::ComponentDefinition) ? entity.parent.entities : Sketchup.active_model.entities
      # Prefer active_entities if entity belongs to it
      active = Sketchup.active_model.active_entities
      entities = active if active.include?(entity)
      record = fetch_record(entities, curve_id)
      return nil unless record

      { curve_id: curve_id, record: record, entities: entities }
    end

    def curve_entities(entities, curve_id)
      faces = []
      edges = []
      entities.each do |ent|
        next unless ent.valid?
        next unless ent.get_attribute(DICT_ENTITY, 'curve_id') == curve_id

        if ent.is_a?(Sketchup::Face)
          faces << ent
        elsif ent.is_a?(Sketchup::Edge)
          edges << ent
        end
      end
      { faces: faces, edges: edges }
    end

    def tag_entity(ent, curve_id, role)
      return unless ent && ent.valid?

      ent.set_attribute(DICT_ENTITY, 'curve_id', curve_id)
      ent.set_attribute(DICT_ENTITY, 'role', role)
    end

    def apply_curve(entities, info, radius, segments, style, existing_curve_id: nil)
      geom = compute_curve_points(info, radius, segments, style)
      curve_id = existing_curve_id || "dc_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"

      if info[:kind] == :edge_3d
        apply_edge_3d(entities, info, geom, radius, curve_id)
      else
        apply_corner_2d(entities, info, geom, radius, curve_id)
      end

      curve_id
    end

    def apply_edge_3d(entities, info, geom, radius, curve_id)
      bot_pts = geom[:bot_pts]
      top_pts = geom[:top_pts]
      style   = geom[:style]

      edge   = info[:edge]
      v0     = info[:v0]
      v1     = info[:v1]
      f1     = info[:f1]
      f2     = info[:f2]
      cap0   = info[:cap0]
      cap1   = info[:cap1]
      convex = info[:convex]

      f1_mat = f1.material
      f1_bmat = f1.back_material
      f1_layer = f1.layer
      f2_mat = f2.material
      f2_bmat = f2.back_material

      strip_mat   = f1_mat || f2_mat
      strip_bmat  = f1_bmat || f2_bmat
      strip_layer = f1_layer

      cap0_props = cap0 ? { mat: cap0.material, bmat: cap0.back_material, layer: cap0.layer, normal: cap0.normal } : nil
      cap1_props = cap1 ? { mat: cap1.material, bmat: cap1.back_material, layer: cap1.layer, normal: cap1.normal } : nil

      tan_e1 = entities.add_line(bot_pts.first, top_pts.first)
      tan_e2 = entities.add_line(bot_pts.last, top_pts.last)
      raise 'Gagal membuat garis batas tangent.' unless tan_e1 && tan_e2

      bot_arc = (0...(bot_pts.size - 1)).map { |k| entities.add_line(bot_pts[k], bot_pts[k + 1]) }
      top_arc = (0...(top_pts.size - 1)).map { |k| entities.add_line(top_pts[k], top_pts[k + 1]) }
      raise 'Gagal membuat garis lengkung ujung.' if bot_arc.any?(&:nil?) || top_arc.any?(&:nil?)

      v0_pos = v0.position
      v1_pos = v1.position
      ex_1_0 = v0.edges.find { |ed| ed != edge && ed.other_vertex(v0).position.distance(bot_pts.first) < 1.0e-3 }
      ex_2_0 = v0.edges.find { |ed| ed != edge && ed.other_vertex(v0).position.distance(bot_pts.last) < 1.0e-3 }
      ex_1_1 = v1.edges.find { |ed| ed != edge && ed.other_vertex(v1).position.distance(top_pts.first) < 1.0e-3 }
      ex_2_1 = v1.edges.find { |ed| ed != edge && ed.other_vertex(v1).position.distance(top_pts.last) < 1.0e-3 }

      stub_1_0 = ex_1_0 || entities.add_line(v0_pos, bot_pts.first)
      stub_2_0 = ex_2_0 || entities.add_line(v0_pos, bot_pts.last)
      stub_1_1 = ex_1_1 || entities.add_line(v1_pos, top_pts.first)
      stub_2_1 = ex_2_1 || entities.add_line(v1_pos, top_pts.last)

      to_erase = [edge]
      pending_caps = []

      if convex && ex_1_0 && ex_2_0
        to_erase.push(stub_1_0, stub_2_0)
      else
        pending_caps << {
          s1: stub_1_0, s2: stub_2_0, arcs: bot_arc,
          props: cap0_props, out_dir: v0_pos - v1_pos
        }
      end

      if convex && ex_1_1 && ex_2_1
        to_erase.push(stub_1_1, stub_2_1)
      else
        pending_caps << {
          s1: stub_1_1, s2: stub_2_1, arcs: top_arc,
          props: cap1_props, out_dir: v1_pos - v0_pos
        }
      end

      to_erase = to_erase.compact.uniq.select(&:valid?)
      entities.erase_entities(to_erase) unless to_erase.empty?

      pending_caps.each do |pc|
        s1 = pc[:s1]
        s2 = pc[:s2]
        arcs = pc[:arcs].select(&:valid?)
        next unless s1 && s1.valid? && s2 && s2.valid? && arcs.size == pc[:arcs].size

        wf = entities.add_face([s1, s2] + arcs)
        if wf && wf.valid?
          ref_n = pc[:props] ? pc[:props][:normal] : pc[:out_dir]
          wf.reverse! if ref_n && ref_n.length > 1.0e-6 && wf.normal.dot(ref_n) < 0
          if pc[:props]
            wf.material = pc[:props][:mat]
            wf.back_material = pc[:props][:bmat]
            wf.layer = pc[:props][:layer]
          end
        end

        [s1, s2].each do |st|
          next unless st && st.valid?
          next unless st.faces.size == 2 && st.faces[0].normal.samedirection?(st.faces[1].normal)

          entities.erase_entities(st)
        end
      end

      mid_edges = (1...(bot_pts.size - 1)).map { |k| entities.add_line(bot_pts[k], top_pts[k]) }
      raise 'Gagal membuat segmen lengkungan.' if mid_edges.any?(&:nil?)

      long_edges = [tan_e1] + mid_edges + [tan_e2]
      strip_faces = []
      (0...bot_arc.size).each do |k|
        qf = entities.add_face([bot_arc[k], long_edges[k + 1], top_arc[k], long_edges[k]])
        raise 'Gagal membentuk bidang lengkung.' unless qf

        strip_faces << qf
      end

      # Align normals of the curve strip consistently with adjacent f1 (or f2).
      f1_rem = tan_e1.faces.find { |f| !strip_faces.include?(f) }
      if f1_rem
        strip_faces[0].reverse! if tan_e1.reversed_in?(strip_faces[0]) == tan_e1.reversed_in?(f1_rem)
        (1...strip_faces.size).each do |k|
          shared = long_edges[k]
          strip_faces[k].reverse! if shared.reversed_in?(strip_faces[k]) == shared.reversed_in?(strip_faces[k - 1])
        end
      else
        f2_rem = tan_e2.faces.find { |f| !strip_faces.include?(f) }
        if f2_rem && tan_e2.reversed_in?(strip_faces.last) == tan_e2.reversed_in?(f2_rem)
          strip_faces.last.reverse!
        end
        (strip_faces.size - 2).downto(0) do |k|
          shared = long_edges[k + 1]
          strip_faces[k].reverse! if shared.reversed_in?(strip_faces[k]) == shared.reversed_in?(strip_faces[k + 1])
        end
      end

      strip_faces.each do |qf|
        qf.material = strip_mat
        qf.back_material = strip_bmat
        qf.layer = strip_layer
        tag_entity(qf, curve_id, 'strip')
      end

      if style != 'chamfer'
        mid_edges.each do |ed|
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        end
        if bot_arc.size > 1 && entities.respond_to?(:weld)
          entities.weld(bot_arc)
          entities.weld(top_arc)
        end
      end

      tag_entity(tan_e1, curve_id, 'tan1')
      tag_entity(tan_e2, curve_id, 'tan2')
      mid_edges.each { |ed| tag_entity(ed, curve_id, 'mid') }
      bot_arc.each { |ed| tag_entity(ed, curve_id, 'bot_arc') }
      top_arc.each { |ed| tag_entity(ed, curve_id, 'top_arc') }

      store_record(entities, {
        'id' => curve_id,
        'kind' => 'edge_3d',
        'radius' => radius.to_f,
        'segments' => geom[:segments],
        'style' => style,
        'convex' => convex,
        'max_radius' => info[:max_radius].to_f,
        'angle_deg' => info[:angle_deg],
        'p0' => info[:p0].to_a,
        'p1' => info[:p1].to_a
      })
    end

    def apply_corner_2d(entities, info, geom, radius, curve_id)
      arc_pts = geom[:arc_pts]
      style   = geom[:style]
      vertex  = info[:vertex]
      face    = info[:face]
      convex  = info[:convex]

      face_props = { mat: face.material, bmat: face.back_material, layer: face.layer, normal: face.normal }

      arc_edges = (0...(arc_pts.size - 1)).map { |k| entities.add_line(arc_pts[k], arc_pts[k + 1]) }
      raise 'Gagal membuat lengkungan 2D.' if arc_edges.any?(&:nil?)

      stub1 = vertex.edges.find { |ed| ed.other_vertex(vertex).position.distance(arc_pts.first) < 1.0e-3 }
      stub2 = vertex.edges.find { |ed| ed.other_vertex(vertex).position.distance(arc_pts.last) < 1.0e-3 }

      unless convex
        if stub1 && stub2
          w = entities.add_face([stub1, stub2] + arc_edges)
          if w
            w.reverse! if w.normal.dot(face_props[:normal]) < 0
            w.material = face_props[:mat]
            w.back_material = face_props[:bmat]
            w.layer = face_props[:layer]
          end
        end
      end

      to_erase = [stub1, stub2].compact.select(&:valid?)
      entities.erase_entities(to_erase) unless to_erase.empty?

      if style != 'chamfer' && arc_edges.size > 1 && entities.respond_to?(:weld)
        entities.weld(arc_edges)
      end

      arc_edges.each { |ed| tag_entity(ed, curve_id, 'arc_2d') }

      store_record(entities, {
        'id' => curve_id,
        'kind' => 'corner_2d',
        'radius' => radius.to_f,
        'segments' => geom[:segments],
        'style' => style,
        'convex' => convex,
        'max_radius' => info[:max_radius].to_f,
        'angle_deg' => info[:angle_deg],
        'p0' => info[:p0].to_a
      })
    end

    # Safely merge collinear 2-edge vertices left behind when restoring a curve.
    def heal_collinear_vertex(entities, pt)
      v = nil
      entities.grep(Sketchup::Edge).each do |ed|
        next unless ed.valid?
        [ed.start, ed.end].each do |vt|
          if vt.position.distance(pt) < 1.0e-3
            v = vt
            break
          end
        end
        break if v
      end
      return unless v && v.valid? && v.edges.size == 2

      ea, eb = v.edges
      return unless ea.faces.sort_by(&:object_id) == eb.faces.sort_by(&:object_id)
      return unless ea.faces.all? { |f| f.loops.size == 1 }

      va = ea.other_vertex(v)
      vb = eb.other_vertex(v)
      da = (v.position - va.position).normalize
      db = (vb.position - v.position).normalize
      return unless da.dot(db) > 0.999999

      saved_faces = ea.faces.map do |f|
        { mat: f.material, bmat: f.back_material, layer: f.layer, normal: f.normal }
      end
      pa = va.position
      pb = vb.position
      entities.erase_entities([ea, eb])
      merged = entities.add_line(pa, pb)
      return unless merged

      merged.find_faces
      merged.faces.each do |nf|
        match = saved_faces.find { |sf| nf.normal.parallel?(sf[:normal]) }
        next unless match

        nf.reverse! if nf.normal.dot(match[:normal]) < 0
        nf.material = match[:mat]
        nf.back_material = match[:bmat]
        nf.layer = match[:layer]
      end
    end

    def restore_curve(entities, curve_id)
      record = fetch_record(entities, curve_id)
      raise 'Data modular curve tidak ditemukan.' unless record

      items = curve_entities(entities, curve_id)
      if record['kind'] == 'corner_2d'
        restore_corner_2d(entities, curve_id, record, items)
      else
        restore_edge_3d(entities, curve_id, record, items)
      end
    end

    def restore_edge_3d(entities, curve_id, record, items)
      strip_faces = items[:faces]
      edges = items[:edges]

      tan1 = edges.find { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'tan1' }
      tan2 = edges.find { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'tan2' }
      bot_arc = edges.select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'bot_arc' }
      top_arc = edges.select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'top_arc' }
      mid_edges = edges.select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'mid' }

      raise 'Geometri curve sudah berubah dan tidak dapat direstorasi otomatis.' unless tan1 && tan2 && !bot_arc.empty? && !top_arc.empty?

      f1 = (tan1.faces - strip_faces).first
      f2 = (tan2.faces - strip_faces).first
      cap0 = (bot_arc.flat_map(&:faces) - strip_faces).first
      cap1 = (top_arc.flat_map(&:faces) - strip_faces).first

      bot_verts = bot_arc.flat_map(&:vertices).uniq
      t1_bot = tan1.vertices.find { |v| bot_verts.include?(v) } || tan1.start
      t1_top = tan1.other_vertex(t1_bot)
      t2_bot = tan2.vertices.find { |v| bot_verts.include?(v) } || tan2.start
      t2_top = tan2.other_vertex(t2_bot)

      p1_bot = t1_bot.position
      p1_top = t1_top.position
      p2_bot = t2_bot.position
      p2_top = t2_top.position

      v0_pos = nil
      v1_pos = nil

      if f1 && f2 && f1.normal.cross(f2.normal).length > 1.0e-3
        corner_line = Geom.intersect_plane_plane(f1.plane, f2.plane)
        if corner_line
          plane0 = cap0 ? cap0.plane : [p1_bot, corner_line[1]]
          plane1 = cap1 ? cap1.plane : [p1_top, corner_line[1]]
          v0_pos = Geom.intersect_line_plane(corner_line, plane0)
          v1_pos = Geom.intersect_line_plane(corner_line, plane1)
        end
      end

      v0_pos ||= Geom::Point3d.new(*record['p0'])
      v1_pos ||= Geom::Point3d.new(*record['p1'])

      convex = record['convex'] != false

      f1_props = f1 ? { mat: f1.material, bmat: f1.back_material, layer: f1.layer, normal: f1.normal } : nil
      f2_props = f2 ? { mat: f2.material, bmat: f2.back_material, layer: f2.layer, normal: f2.normal } : nil
      cap0_props = cap0 ? { mat: cap0.material, bmat: cap0.back_material, layer: cap0.layer, normal: cap0.normal } : nil
      cap1_props = cap1 ? { mat: cap1.material, bmat: cap1.back_material, layer: cap1.layer, normal: cap1.normal } : nil

      corner_e = entities.add_line(v0_pos, v1_pos)
      e1_0_ext = entities.add_line(p1_bot, v0_pos)
      e2_0_ext = entities.add_line(p2_bot, v0_pos)
      e1_1_ext = entities.add_line(p1_top, v1_pos)
      e2_1_ext = entities.add_line(p2_top, v1_pos)

      if f1_props && e1_0_ext && e1_1_ext && corner_e
        ef1 = entities.add_face([tan1, e1_0_ext, corner_e, e1_1_ext])
        if ef1
          ef1.reverse! if ef1.normal.dot(f1_props[:normal]) < 0
          ef1.material = f1_props[:mat]
          ef1.back_material = f1_props[:bmat]
          ef1.layer = f1_props[:layer]
        end
      end

      if f2_props && e2_0_ext && e2_1_ext && corner_e
        ef2 = entities.add_face([tan2, e2_0_ext, corner_e, e2_1_ext])
        if ef2
          ef2.reverse! if ef2.normal.dot(f2_props[:normal]) < 0
          ef2.material = f2_props[:mat]
          ef2.back_material = f2_props[:bmat]
          ef2.layer = f2_props[:layer]
        end
      end

      if convex
        if cap0_props && e1_0_ext && e2_0_ext
          ec0 = entities.add_face([e1_0_ext, e2_0_ext] + bot_arc)
          if ec0
            ec0.reverse! if ec0.normal.dot(cap0_props[:normal]) < 0
            ec0.material = cap0_props[:mat]
            ec0.back_material = cap0_props[:bmat]
            ec0.layer = cap0_props[:layer]
          end
        end
        if cap1_props && e1_1_ext && e2_1_ext
          ec1 = entities.add_face([e1_1_ext, e2_1_ext] + top_arc)
          if ec1
            ec1.reverse! if ec1.normal.dot(cap1_props[:normal]) < 0
            ec1.material = cap1_props[:mat]
            ec1.back_material = cap1_props[:bmat]
            ec1.layer = cap1_props[:layer]
          end
        end
      end

      to_erase = (strip_faces + mid_edges + bot_arc + top_arc + [tan1, tan2]).compact.select(&:valid?)
      entities.erase_entities(to_erase) unless to_erase.empty?

      [e1_0_ext, e2_0_ext, e1_1_ext, e2_1_ext].compact.uniq.select(&:valid?).each do |ex|
        next unless ex.faces.size == 2 && ex.faces[0].normal.parallel?(ex.faces[1].normal)

        entities.erase_entities(ex)
      end

      [p1_bot, p2_bot, p1_top, p2_top].each { |pt| heal_collinear_vertex(entities, pt) }
      delete_record(entities, curve_id)

      # Re-locate corner edge if merging recreated it
      unless corner_e && corner_e.valid?
        corner_e = entities.grep(Sketchup::Edge).find do |ed|
          (ed.start.position.distance(v0_pos) < 1.0e-3 && ed.end.position.distance(v1_pos) < 1.0e-3) ||
            (ed.end.position.distance(v0_pos) < 1.0e-3 && ed.start.position.distance(v1_pos) < 1.0e-3)
        end
      end

      { kind: :edge_3d, edge: corner_e }
    end

    def restore_corner_2d(entities, curve_id, record, items)
      arc_edges = items[:edges].select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'arc_2d' }
      raise 'Geometri lengkungan 2D sudah berubah.' if arc_edges.empty?

      face = arc_edges.flat_map(&:faces).uniq.first
      face_props = face ? { mat: face.material, bmat: face.back_material, layer: face.layer, normal: face.normal } : nil

      # Find the two endpoints of the arc chain
      end_verts = arc_edges.flat_map(&:vertices).group_by(&:itself).select { |_, arr| arr.size == 1 }.keys
      raise 'Lengkungan 2D tidak memiliki 2 titik ujung yang jelas.' unless end_verts.size == 2

      v_a, v_b = end_verts
      pa = v_a.position
      pb = v_b.position

      adj_a = (v_a.edges - arc_edges).first
      adj_b = (v_b.edges - arc_edges).first
      v0_pos = nil
      if adj_a && adj_b
        v0_pos = Geom.intersect_line_line(adj_a.line, adj_b.line)
      end
      v0_pos ||= Geom::Point3d.new(*record['p0'])
      convex = record['convex'] != false

      e1_ext = entities.add_line(pa, v0_pos)
      e2_ext = entities.add_line(pb, v0_pos)

      if convex && face_props && e1_ext && e2_ext
        cf = entities.add_face([e1_ext, e2_ext] + arc_edges)
        if cf
          cf.reverse! if cf.normal.dot(face_props[:normal]) < 0
          cf.material = face_props[:mat]
          cf.back_material = face_props[:bmat]
          cf.layer = face_props[:layer]
        end
      end

      to_erase = arc_edges.select(&:valid?)
      entities.erase_entities(to_erase) unless to_erase.empty?

      [pa, pb].each { |pt| heal_collinear_vertex(entities, pt) }
      delete_record(entities, curve_id)

      corner_v = nil
      entities.grep(Sketchup::Edge).each do |ed|
        [ed.start, ed.end].each do |vt|
          if vt.position.distance(v0_pos) < 1.0e-3
            corner_v = vt
            break
          end
        end
        break if corner_v
      end

      { kind: :corner_2d, vertex: corner_v }
    end

    def update_curve(entities, curve_id, radius, segments, style)
      restored = restore_curve(entities, curve_id)
      if restored[:kind] == :edge_3d
        info = analyze_edge_3d(restored[:edge])
        raise 'Edge hasil restorasi tidak dapat dianalisis ulang.' unless info
      else
        info = analyze_corner_2d(restored[:vertex])
        raise 'Sudut 2D hasil restorasi tidak dapat dianalisis ulang.' unless info
      end
      apply_curve(entities, info, radius, segments, style, existing_curve_id: curve_id)
    end
  end
end

