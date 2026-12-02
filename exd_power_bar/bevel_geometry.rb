require 'sketchup.rb'
require 'json'

module EXDPowerBar
  module BevelGeometry
    extend self

    DICT_ENTITY = 'DantaRoundBevel'.freeze
    DICT_STORE  = 'DantaRoundBevels'.freeze
    MIN_CHORD   = 0.002 # inches (~0.05 mm)

    # Closest point (exact intersection when lines meet) between two 3D lines [pt, vec].
    def closest_midpoint_lines(l1, l2)
      pt = Geom.intersect_line_line(l1, l2)
      return pt if pt

      p1 = l1[0]
      d1 = l1[1].normalize
      p2 = l2[0]
      d2 = l2[1].normalize
      r = p1 - p2
      a = d1.dot(d1)
      e = d2.dot(d2)
      f = d2.dot(r)
      b = d1.dot(d2)
      c = d1.dot(r)
      denom = a * e - b * b
      if denom.abs < 1.0e-8
        bisec_n = (d1 + d2).length > 1.0e-6 ? (d1 + d2).normalize : d1
        q1 = Geom.intersect_line_plane(l1, [p1, bisec_n]) || p1
        q2 = Geom.intersect_line_plane(l2, [p1, bisec_n]) || p2
        return Geom::Point3d.linear_combination(0.5, q1, 0.5, q2)
      end

      s = (b * f - c * e) / denom
      t = (a * f - b * c) / denom
      q1 = p1.offset(d1, s)
      q2 = p2.offset(d2, t)
      Geom::Point3d.linear_combination(0.5, q1, 0.5, q2)
    end

    # Signed-volume test on the connected manifold shell to detect inside-out geometry.
    def shell_normal_sign(seed_face)
      visited = {}
      queue = [seed_face]
      visited[seed_face.object_id] = seed_face
      closed = true
      vol6 = 0.0

      while !queue.empty? && visited.size <= 1500
        f = queue.shift
        if f.edges.any? { |ed| ed.faces.size != 2 }
          closed = false
        end

        pts = f.outer_loop.vertices.map(&:position)
        if pts.size >= 3
          p0 = pts.first
          n = f.normal
          winding = (1...(pts.size - 1)).sum { |i| (pts[i] - p0).cross(pts[i + 1] - p0).dot(n) }
          pts.reverse! if winding < 0
          (1...(pts.size - 1)).each do |i|
            v0 = pts[0].to_a
            v1 = pts[i].to_a
            v2 = pts[i + 1].to_a
            cx = v1[1] * v2[2] - v1[2] * v2[1]
            cy = v1[2] * v2[0] - v1[0] * v2[2]
            cz = v1[0] * v2[1] - v1[1] * v2[0]
            vol6 += v0[0] * cx + v0[1] * cy + v0[2] * cz
          end
        end

        f.edges.each do |ed|
          ed.faces.each do |nf|
            next if visited[nf.object_id]
            visited[nf.object_id] = nf
            queue << nf
          end
        end
      end

      return 1.0 unless closed && visited.size <= 1500
      vol6 < -1.0e-6 ? -1.0 : 1.0
    end

    # Given edge e_curr and one of its faces f_curr, walk around vertex v (without crossing e_curr or e_next)
    # to find the matching face on the same side of e_next.
    def walk_side_face(v, e_curr, f_curr, e_next)
      return f_curr if e_next.faces.include?(f_curr)

      visited_faces = { f_curr.object_id => true }
      queue = [f_curr]
      while !queue.empty?
        f = queue.shift
        (v.edges & f.edges).each do |ed|
          next if ed == e_curr
          return (e_next.faces & f.edges.flat_map(&:faces)).first || f if ed == e_next

          ed.faces.each do |nf|
            next if visited_faces[nf.object_id]
            return nf if e_next.faces.include?(nf)

            visited_faces[nf.object_id] = true
            queue << nf
          end
        end
      end

      # Geometric fallback: closest inward direction alignment
      e_next_f1, e_next_f2 = e_next.faces
      in_curr = inward_vec(e_curr, f_curr)
      in1 = inward_vec(e_next, e_next_f1)
      in2 = inward_vec(e_next, e_next_f2)
      in1.dot(in_curr) >= in2.dot(in_curr) ? e_next_f1 : e_next_f2
    end

    def inward_vec(edge, face)
      vec = edge.end.position - edge.start.position
      (edge.reversed_in?(face) ? vec.cross(face.normal) : face.normal.cross(vec)).normalize
    end

    # Collect connected edges forming a natural loop or curve chain from seed_edge.
    def collect_loop_from_edge(seed_edge)
      return [] unless seed_edge && seed_edge.valid? && seed_edge.faces.size == 2

      f1, f2 = seed_edge.faces
      lp1 = f1.loops.find { |lp| lp.edges.include?(seed_edge) }
      lp2 = f2.loops.find { |lp| lp.edges.include?(seed_edge) }

      # Priority 1: If seed_edge is on an inner cutout loop (like a window/panel opening), return that whole loop!
      if lp1 && lp1 != f1.outer_loop
        return lp1.edges.select { |ed| ed.faces.size == 2 && !flat_edge?(ed) }
      end
      if lp2 && lp2 != f2.outer_loop
        return lp2.edges.select { |ed| ed.faces.size == 2 && !flat_edge?(ed) }
      end

      # Priority 2: If seed_edge is part of a Curve, pick the face loop that contains all edges of that Curve!
      if seed_edge.curve
        curve_edges = seed_edge.curve.edges
        if lp1 && (curve_edges - lp1.edges).empty?
          return lp1.edges.select { |ed| ed.faces.size == 2 && !flat_edge?(ed) }
        end
        if lp2 && (curve_edges - lp2.edges).empty?
          return lp2.edges.select { |ed| ed.faces.size == 2 && !flat_edge?(ed) }
        end
      end

      # Priority 3: Pick the face loop whose edges are all non-flat 2-face edges (preferring larger/horizontal face)
      cands = [lp1, lp2].compact.select do |lp|
        lp.edges.all? { |ed| ed.faces.size == 2 && !flat_edge?(ed) }
      end
      if cands.size == 1
        return cands.first.edges
      elsif cands.size == 2
        f_pick = f1.area >= f2.area ? lp1 : lp2
        return f_pick.edges
      end

      # Fallback: walk smooth/curve-connected non-flat edges
      [seed_edge]
    end

    def flat_edge?(edge)
      return true unless edge.faces.size == 2
      edge.faces[0].normal.cross(edge.faces[1].normal).length < 1.0e-3
    end

    def analyze_selection(raw_edges)
      edges = raw_edges.grep(Sketchup::Edge).uniq.select do |ed|
        ed.valid? && ed.faces.size == 2 && !flat_edge?(ed) && ed.length > MIN_CHORD * 2.0
      end
      return nil if edges.empty?

      edge_set = {}
      edges.each { |ed| edge_set[ed.object_id] = true }

      vert_edges = Hash.new { |h, k| h[k] = [] }
      edges.each do |ed|
        vert_edges[ed.start] << ed
        vert_edges[ed.end] << ed
      end

      # Validate vertex degrees (support 1, 2, 3)
      bad_v = vert_edges.values.any? { |arr| arr.size > 3 }
      return nil if bad_v

      normal_sign = shell_normal_sign(edges.first.faces.first)

      # Partition into connected components so each component gets consistent Side A / Side B orientation.
      edge_info = {}
      visited_e = {}

      edges.each do |seed|
        next if visited_e[seed.object_id]

        # Seed orientation
        fA, fB = seed.faces
        # Prefer larger/planar-loop face as Side A for predictability
        if fB.area > fA.area && seed.curve && fB.loops.any? { |lp| (seed.curve.edges - lp.edges).empty? }
          fA, fB = fB, fA
        end

        queue = [[seed, fA, fB]]
        visited_e[seed.object_id] = true

        while !queue.empty?
          ed, fa, fb = queue.shift
          inA = inward_vec(ed, fa)
          inB = inward_vec(ed, fb)
          angle = inA.angle_between(inB)
          next if angle < 0.02 || angle > Math::PI - 0.02

          half = angle / 2.0
          convex = (inA.dot(fb.normal) * normal_sign) < 0.0

          edge_info[ed.object_id] = {
            edge: ed,
            v0: ed.start,
            v1: ed.end,
            p0: ed.start.position,
            p1: ed.end.position,
            dir: (ed.end.position - ed.start.position).normalize,
            length: ed.length,
            fA: fa,
            fB: fb,
            inA: inA,
            inB: inB,
            angle: angle,
            half: half,
            tan_half: Math.tan(half),
            convex: convex
          }

          [ed.start, ed.end].each do |v|
            inc = vert_edges[v]
            next unless inc.size == 2

            nxt = (inc - [ed]).first
            next if visited_e[nxt.object_id]

            nxt_fa = walk_side_face(v, ed, fa, nxt)
            nxt_fb = (nxt.faces - [nxt_fa]).first
            visited_e[nxt.object_id] = true
            queue << [nxt, nxt_fa, nxt_fb]
          end
        end
      end

      return nil if edge_info.empty?

      # Compute safe max_radius across all selected edges & adjacent face spans
      max_r = Float::INFINITY
      edge_info.each_value do |info|
        ed = info[:edge]
        # Available width on fA and fB from non-selected edges at v0 & v1
        [info[:v0], info[:v1]].each do |v|
          deg = vert_edges[v].size
          if deg == 1
            [info[:fA], info[:fB]].each do |face|
              lp = face.loops.find { |l| l.edges.include?(ed) }
              adj = (v.edges & lp.edges).find { |ae| ae != ed }
              next unless adj

              u = (adj.other_vertex(v).position - v.position).normalize
              in_v = face == info[:fA] ? info[:inA] : info[:inB]
              dot = u.dot(in_v)
              if dot > 1.0e-3
                span = adj.length * dot
                # If opposite edge on adj is also selected, halve limit
                opp_v = adj.other_vertex(v)
                span *= 0.48 if vert_edges.key?(opp_v)
                max_r = [max_r, span * 0.9 * info[:tan_half]].min
              end
            end
          elsif deg == 2
            # Check non-selected edges on fA and fB (e.g. thickness edges of the frame!)
            (v.edges - vert_edges[v]).each do |adj|
              next unless adj.faces.include?(info[:fA]) || adj.faces.include?(info[:fB])

              u = (adj.other_vertex(v).position - v.position).normalize
              face = adj.faces.include?(info[:fA]) ? info[:fA] : info[:fB]
              in_v = face == info[:fA] ? info[:inA] : info[:inB]
              dot = u.dot(in_v)
              if dot > 1.0e-3
                span = adj.length * dot
                opp_v = adj.other_vertex(v)
                span *= 0.48 if vert_edges.key?(opp_v)
                max_r = [max_r, span * 0.9 * info[:tan_half]].min
              end
            end
          end
        end

        # Also constrain against straight edge length when endpoints turn sharply
        len_limit = info[:length] * 0.45 * info[:tan_half]
        # For smooth curve segments (turn < 35 deg), setback along edge is tiny, so use face span rather than segment chord!
        is_curved_seg = [info[:v0], info[:v1]].all? do |v|
          inc = vert_edges[v]
          inc.size == 2 && (inc[0].line[1].angle_between(inc[1].line[1]) < 0.65 || (Math::PI - inc[0].line[1].angle_between(inc[1].line[1])) < 0.65)
        end
        max_r = [max_r, len_limit].min unless is_curved_seg
      end

      # Fallback bound using bounding box if faces had no non-selected edges
      if !max_r.finite?
        bb = Geom::BoundingBox.new
        edge_info.each_value { |info| bb.add(info[:p0], info[:p1]) }
        max_r = [bb.diagonal * 0.15, 1.0].max
      end

      return nil if max_r <= MIN_CHORD

      {
        edges: edges,
        edge_set: edge_set,
        edge_info: edge_info,
        vert_edges: vert_edges,
        max_radius: max_r,
        convex_default: edge_info.values.first[:convex]
      }
    end

    def cross_section_pts(info, radius, seg_count, style)
      p0 = info[:p0]
      inA = info[:inA]
      inB = info[:inB]
      angle = info[:angle]
      half = info[:half]
      t = radius / info[:tan_half]

      pA = p0.offset(inA, t)
      pB = p0.offset(inB, t)

      case style
      when 'chamfer'
        [pA, pB]
      when 'cove'
        axis = (pA - p0).cross(pB - p0)
        raise 'This corner can’t take a cove.' if axis.length < 1.0e-9

        axis.normalize!
        (0..seg_count).map do |k|
          pA.transform(Geom::Transformation.rotation(p0, axis, angle * k.to_f / seg_count))
        end
      else # 'fillet'
        bisec = (inA + inB).normalize
        center = p0.offset(bisec, radius / Math.sin(half))
        axis = (pA - center).cross(pB - center)
        raise 'Radius is too small to round this edge.' if axis.length < 1.0e-9

        axis.normalize!
        sweep = Math::PI - angle
        (0..seg_count).map do |k|
          pA.transform(Geom::Transformation.rotation(center, axis, sweep * k.to_f / seg_count))
        end
      end
    end

    def compute_bevel(plan, radius, segments, style)
      r = radius.to_f
      raise 'Radius must be more than 0.' unless r > MIN_CHORD
      raise "Radius melebihi batas maksimum (#{Sketchup.format_length(plan[:max_radius])})." if r > plan[:max_radius]

      style = style.to_s
      seg_count = style == 'chamfer' ? 1 : segments.to_i.clamp(2, 32)
      edge_info = plan[:edge_info]
      vert_edges = plan[:vert_edges]

      # Build cross-section rail lines for each edge
      cross_by_edge = {}
      rails_by_edge = {}
      edge_info.each do |eid, info|
        pts = cross_section_pts(info, r, seg_count, style)
        cross_by_edge[eid] = pts
        rails_by_edge[eid] = pts.map { |pt| [pt, info[:dir]] }
      end

      # Compute miter vertices for deg 1 & deg 2, and 3-way corner patches for deg 3
      edge_end_pts = {} # [eid, v.object_id] => Array<Point3d> of size seg_count+1 (ordered inA -> inB of that edge!)
      patches_3way = [] # Array of hashes for deg 3 spherical/chamfer corners

      vert_edges.each do |v, inc|
        if inc.size == 1
          ed = inc.first
          info = edge_info[ed.object_id]
          lpA = info[:fA].loops.find { |lp| lp.edges.include?(ed) }
          lpB = info[:fB].loops.find { |lp| lp.edges.include?(ed) }
          eA = (v.edges & lpA.edges).find { |ae| ae != ed }
          eB = (v.edges & lpB.edges).find { |ae| ae != ed }
          cap = (eA && eB) ? ((eA.faces & eB.faces) - [info[:fA], info[:fB]]).first : nil
          plane = if cap
                    cap.plane
                  elsif eA && eB
                    uA = (eA.other_vertex(v).position - v.position).normalize
                    uB = (eB.other_vertex(v).position - v.position).normalize
                    uA.cross(uB).length > 1.0e-3 ? [v.position, uA.cross(uB).normalize] : [v.position, info[:dir]]
                  else
                    [v.position, info[:dir]]
                  end
          pts = rails_by_edge[ed.object_id].map { |line| Geom.intersect_line_plane(line, plane) }
          raise 'Couldn’t project the bevel ends onto the end faces.' if pts.any?(&:nil?)

          edge_end_pts[[ed.object_id, v.object_id]] = { pts: pts, cap: cap }
        elsif inc.size == 2
          e1, e2 = inc
          r1 = rails_by_edge[e1.object_id]
          r2 = rails_by_edge[e2.object_id]
          # Both e1 and e2 have consistent Side A -> Side B ordering!
          pts = (0..seg_count).map { |k| closest_midpoint_lines(r1[k], r2[k]) }
          edge_end_pts[[e1.object_id, v.object_id]] = { pts: pts, cap: nil }
          edge_end_pts[[e2.object_id, v.object_id]] = { pts: pts, cap: nil }
        elsif inc.size == 3
          patch = build_3way_corner(v, inc, edge_info, rails_by_edge, r, seg_count, style)
          patches_3way << patch
          patch[:edge_arcs].each do |eid, arc_pts|
            edge_end_pts[[eid, v.object_id]] = { pts: arc_pts, cap: nil }
          end
        end
      end

      # Validate segment spacing
      edge_info.each do |eid, info|
        p_start = edge_end_pts[[eid, info[:v0].object_id]][:pts]
        p_end   = edge_end_pts[[eid, info[:v1].object_id]][:pts]
        (0..seg_count).each do |k|
          if p_start[k].distance(p_end[k]) < MIN_CHORD
            raise 'Segments are too short at this corner. Use a smaller radius.'
          end
        end
        (0...seg_count).each do |k|
          if p_start[k].distance(p_start[k + 1]) < MIN_CHORD && p_end[k].distance(p_end[k + 1]) < MIN_CHORD
            raise 'Segments are too small for SketchUp. Use fewer segments or a larger radius.'
          end
        end
      end

      {
        seg_count: seg_count,
        style: style,
        radius: r,
        edge_end_pts: edge_end_pts,
        patches_3way: patches_3way
      }
    end

    def build_3way_corner(v, inc, edge_info, rails_by_edge, radius, seg_count, style)
      # Order 3 edges cyclically around v so each adjacent pair shares a face
      e1 = inc[0]
      e2 = inc.find { |ed| ed != e1 && !(e1.faces & ed.faces).empty? } || inc[1]
      e3 = (inc - [e1, e2]).first

      f12 = (e1.faces & e2.faces).first
      f23 = (e2.faces & e3.faces).first
      f31 = (e3.faces & e1.faces).first
      raise 'This 3-way corner doesn’t close into 3 faces.' unless f12 && f23 && f31

      # Helper to pick rail 0 (Side A) or rail K (Side B) corresponding to a face
      rail_for_face = lambda do |ed, face|
        info = edge_info[ed.object_id]
        face == info[:fA] ? rails_by_edge[ed.object_id].first : rails_by_edge[ed.object_id].last
      end

      p12 = closest_midpoint_lines(rail_for_face.call(e1, f12), rail_for_face.call(e2, f12))
      p23 = closest_midpoint_lines(rail_for_face.call(e2, f23), rail_for_face.call(e3, f23))
      p31 = closest_midpoint_lines(rail_for_face.call(e3, f31), rail_for_face.call(e1, f31))

      # Center of the 3-way corner sphere (intersection of the 3 inward-offset face planes)
      center = if style == 'cove'
                 v.position
               else
                 n12 = f12.normal.dot(p23 - v.position) >= 0 ? f12.normal : f12.normal.reverse
                 n23 = f23.normal.dot(p12 - v.position) >= 0 ? f23.normal : f23.normal.reverse
                 n31 = f31.normal.dot(p12 - v.position) >= 0 ? f31.normal : f31.normal.reverse
                 pl12 = [v.position.offset(n12, radius), n12]
                 pl23 = [v.position.offset(n23, radius), n23]
                 pl31 = [v.position.offset(n31, radius), n31]
                 line12 = Geom.intersect_plane_plane(pl12, pl23)
                 pt = line12 ? Geom.intersect_line_plane(line12, pl31) : nil
                 pt || Geom::Point3d.new((p12.x + p23.x + p31.x) / 3.0, (p12.y + p23.y + p31.y) / 3.0, (p12.z + p23.z + p31.z) / 3.0)
               end

      # Compute end arc for each edge ordered inA -> inB
      slerp_arc = lambda do |pa, pb|
        if seg_count == 1
          [pa, pb]
        else
          va = pa - center
          vb = pb - center
          ang = va.angle_between(vb)
          ax = va.cross(vb)
          if ax.length < 1.0e-9 || ang < 1.0e-4
            (0..seg_count).map { |k| Geom::Point3d.linear_combination(1.0 - k.to_f / seg_count, pa, k.to_f / seg_count, pb) }
          else
            ax.normalize!
            (0..seg_count).map { |k| pa.transform(Geom::Transformation.rotation(center, ax, ang * k.to_f / seg_count)) }
          end
        end
      end

      # Arcs ordered from vertex corner:
      # arc12_31 goes from P12 -> P31 (along e1's cross-section)
      # arc12_23 goes from P12 -> P23 (along e2's cross-section)
      # arc31_23 goes from P31 -> P23 (along e3's cross-section)
      arc_e1_raw = slerp_arc.call(p12, p31)
      arc_e2_raw = slerp_arc.call(p12, p23)
      arc_e3_raw = slerp_arc.call(p31, p23)

      edge_arcs = {}
      edge_arcs[e1.object_id] = edge_info[e1.object_id][:fA] == f12 ? arc_e1_raw : arc_e1_raw.reverse
      edge_arcs[e2.object_id] = edge_info[e2.object_id][:fA] == f12 ? arc_e2_raw : arc_e2_raw.reverse
      edge_arcs[e3.object_id] = edge_info[e3.object_id][:fA] == f31 ? arc_e3_raw : arc_e3_raw.reverse

      # Build triangular grid of K rows from P12 (row 0) to arc_e3_raw (row K)
      grid = []
      (0..seg_count).each do |row|
        if row == 0
          grid << [p12]
        elsif row == seg_count
          grid << arc_e3_raw
        else
          left_pt = arc_e1_raw[row]
          right_pt = arc_e2_raw[row]
          vl = left_pt - center
          vr = right_pt - center
          ang = vl.angle_between(vr)
          ax = vl.cross(vr)
          row_pts = (0..row).map do |col|
            if col == 0
              left_pt
            elsif col == row
              right_pt
            elsif ax.length < 1.0e-9 || ang < 1.0e-4
              t = col.to_f / row
              Geom::Point3d.linear_combination(1.0 - t, left_pt, t, right_pt)
            else
              t = col.to_f / row
              left_pt.transform(Geom::Transformation.rotation(center, ax.normalize, ang * t))
            end
          end
          grid << row_pts
        end
      end

      {
        vertex: v,
        faces: [f12, f23, f31],
        edge_arcs: edge_arcs,
        grid: grid,
        convex: edge_info[e1.object_id][:convex]
      }
    end

    def store_record(entities, record)
      entities.parent.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(entities, bevel_id)
      raw = entities.parent.get_attribute(DICT_STORE, bevel_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def delete_record(entities, bevel_id)
      dict = entities.parent.attribute_dictionary(DICT_STORE, false)
      dict.delete_key(bevel_id) if dict
    end

    def find_bevel_at(entity)
      return nil unless entity && entity.valid?

      bevel_id = entity.get_attribute(DICT_ENTITY, 'bevel_id')
      return nil unless bevel_id.is_a?(String) && !bevel_id.empty?

      active = Sketchup.active_model.active_entities
      entities = active.include?(entity) ? active : entity.parent.entities
      record = fetch_record(entities, bevel_id)
      return nil unless record

      { bevel_id: bevel_id, record: record, entities: entities }
    end

    def bevel_entities(entities, bevel_id)
      faces = []
      edges = []
      entities.each do |ent|
        next unless ent.valid?
        next unless ent.get_attribute(DICT_ENTITY, 'bevel_id') == bevel_id

        if ent.is_a?(Sketchup::Face)
          faces << ent
        elsif ent.is_a?(Sketchup::Edge)
          edges << ent
        end
      end
      { faces: faces, edges: edges }
    end

    def tag_entity(ent, bevel_id, role)
      return unless ent && ent.valid?

      ent.set_attribute(DICT_ENTITY, 'bevel_id', bevel_id)
      ent.set_attribute(DICT_ENTITY, 'role', role)
    end

    def apply_bevel(entities, plan, radius, segments, style, existing_bevel_id: nil)
      comp = compute_bevel(plan, radius, segments, style)
      bevel_id = existing_bevel_id || "db_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"
      seg_count = comp[:seg_count]
      end_pts = comp[:edge_end_pts]
      edge_info = plan[:edge_info]

      # Snapshot original points & edges for modular restore
      orig_verts = []
      vert_idx = {}
      edge_info.each_value do |info|
        [info[:v0], info[:v1]].each do |v|
          next if vert_idx.key?(v.object_id)

          vert_idx[v.object_id] = orig_verts.size
          orig_verts << v
        end
      end
      orig_pts_arr = orig_verts.map { |v| v.position.to_a }
      orig_edge_pairs = []
      edge_to_orig_idx = {}
      edge_info.each do |eid, info|
        edge_to_orig_idx[eid] = orig_edge_pairs.size
        orig_edge_pairs << [vert_idx[info[:v0].object_id], vert_idx[info[:v1].object_id]]
      end

      # Save properties per edge AND per unique neighboring face before editing
      saved_props = {}
      face_records = {}
      edge_info.each do |eid, info|
        fa = info[:fA]
        fb = info[:fB]
        saved_props[eid] = {
          mat: fa.material || fb.material,
          bmat: fa.back_material || fb.back_material,
          layer: fa.layer,
          fa_normal: fa.normal,
          fb_normal: fb.normal,
          convex: info[:convex]
        }
        [[:fA, fa], [:fB, fb]].each do |side, face|
          rec = (face_records[face.object_id] ||= {
            face: face,
            mat: face.material,
            bmat: face.back_material,
            layer: face.layer,
            normal: face.normal,
            orig_edges: [],
            pairs: [],
            rails: []
          })
          rec[:orig_edges] << info[:edge]
          rec[:pairs] << { side: side, eid: eid, info: info }
        end
      end

      face_records.each_value do |rec|
        f = rec[:face]
        f_orig = rec[:orig_edges].uniq
        rec[:is_outer] = (f.outer_loop.edges & f_orig).size == f_orig.size
      end

      # Step 1: Draw rail_a and rail_b edges (trims fA and fB cleanly)
      rail_a_edges = {}
      rail_b_edges = {}
      edge_info.each do |eid, info|
        pts0 = end_pts[[eid, info[:v0].object_id]][:pts]
        pts1 = end_pts[[eid, info[:v1].object_id]][:pts]
        ra = entities.add_line(pts0.first, pts1.first)
        rb = entities.add_line(pts0.last, pts1.last)
        raise 'Couldn’t create the bevel boundary edges.' unless ra && rb

        rail_a_edges[eid] = ra
        rail_b_edges[eid] = rb
      end

      # Step 1b: Ensure closed interior loops on a single face actually split that face!
      temp_bridges = []
      face_records.each_value do |rec|
        f = rec[:face]
        rails = rec[:pairs].map { |pr| pr[:side] == :fA ? rail_a_edges[pr[:eid]] : rail_b_edges[pr[:eid]] }.uniq.select(&:valid?)
        rec[:rails] = rails
        next unless rails.size >= 3
        next unless rails.any? { |r| r.faces.size < 2 }

        # Collect unique (rail_pt, orig_pt) radial pairs along this face
        rad_pairs = []
        seen_v = {}
        rec[:pairs].each do |pr|
          inf = pr[:info]
          [inf[:v0], inf[:v1]].each do |v|
            next if seen_v[v.object_id]
            seen_v[v.object_id] = true
            pts = end_pts[[pr[:eid], v.object_id]][:pts]
            rpt = pr[:side] == :fA ? pts.first : pts.last
            opt = v.position
            next if rpt.distance(opt) < MIN_CHORD

            mid = Geom::Point3d.linear_combination(0.5, rpt, 0.5, opt)
            cls = f.valid? ? f.classify_point(mid) : Sketchup::Face::PointOutside
            if cls == Sketchup::Face::PointInside || cls == Sketchup::Face::PointOnEdge
              rad_pairs << [rpt, opt]
            end
          end
        end

        if rad_pairs.size >= 2
          p_a = rad_pairs[0]
          p_b = rad_pairs[rad_pairs.size / 2]
          b1 = entities.add_line(p_a[0], p_a[1])
          b2 = entities.add_line(p_b[0], p_b[1])
          temp_bridges.push(b1, b2)
          b1.find_faces if b1 && b1.valid? && b1.faces.size < 2
          b2.find_faces if b2 && b2.valid? && b2.faces.size < 2
        end

        if rec[:is_outer]
          rails.each { |r| r.find_faces if r.valid? && r.faces.size < 2 }
        end
      end

      # Step 2: Handle open cap faces (deg == 1)
      cap_arcs = []
      cap_stubs_to_erase = []
      pending_caps = []
      keep_cap_stubs = []
      cap_wedge_faces = []
      cap_props = []

      plan[:vert_edges].each do |v, inc|
        next unless inc.size == 1

        ed = inc.first
        info = edge_info[ed.object_id]
        entry = end_pts[[ed.object_id, v.object_id]]
        pts = entry[:pts]
        cap = entry[:cap]
        v_pos = v.position
        other_pos = ed.other_vertex(v).position

        arc_edges = (0...seg_count).map { |k| entities.add_line(pts[k], pts[k + 1]) }
        raise 'Couldn’t create the bevel ends.' if arc_edges.any?(&:nil?)

        cap_arcs.concat(arc_edges)
        if cap && cap.valid?
          cap_props << { arcs: arc_edges, mat: cap.material, bmat: cap.back_material, layer: cap.layer }
        end
        existed_a = v.edges.find { |e| e != ed && e.other_vertex(v).position.distance(pts.first) < 1.0e-3 }
        existed_b = v.edges.find { |e| e != ed && e.other_vertex(v).position.distance(pts.last) < 1.0e-3 }
        s_a = existed_a || entities.add_line(v_pos, pts.first)
        s_b = existed_b || entities.add_line(v_pos, pts.last)

        if info[:convex] && existed_a && existed_b
          # Flush convex corner on an existing cap face: trim corner stubs as before
          cap_stubs_to_erase.push(s_a, s_b)
        else
          # Concave corner OR interior T-step end: keep s_a/s_b intact during Step 3
          # so fA/fB split cleanly without losing faces, then build & merge end-cap face in Step 3c
          pending_caps << {
            v_pos: v_pos,
            other_pos: other_pos,
            s_a: s_a,
            s_b: s_b,
            existed_a: !existed_a.nil?,
            existed_b: !existed_b.nil?,
            arc_edges: arc_edges,
            cap_normal: (cap && cap.valid?) ? cap.normal.clone : nil,
            cap_mat: (cap && cap.valid?) ? cap.material : nil,
            cap_bmat: (cap && cap.valid?) ? cap.back_material : nil,
            cap_layer: (cap && cap.valid?) ? cap.layer : nil
          }
        end
      end

      # Step 3: Erase original selected edges, flush convex stubs, & temp split bridges
      orig_edge_objs = edge_info.values.map { |i| i[:edge] }.select(&:valid?)
      to_erase_init = (orig_edge_objs + cap_stubs_to_erase + temp_bridges).compact.uniq.select(&:valid?)
      entities.erase_entities(to_erase_init) unless to_erase_init.empty?

      # Step 3c: Build concave / T-step end-cap faces and merge coplanar interior seams
      pending_caps.each do |pc|
        s_a = pc[:s_a]
        s_b = pc[:s_b]
        arcs = pc[:arc_edges].select(&:valid?)
        next unless s_a && s_a.valid? && s_b && s_b.valid? && arcs.size == seg_count

        wf = entities.add_face([s_a, s_b] + arcs)
        if wf && wf.valid?
          ref_n = pc[:cap_normal] || (pc[:v_pos] - pc[:other_pos])
          wf.reverse! if ref_n && ref_n.length > 1.0e-6 && wf.normal.dot(ref_n) < 0
          wf.material = pc[:cap_mat] if pc[:cap_mat]
          wf.back_material = pc[:cap_bmat] if pc[:cap_bmat]
          wf.layer = pc[:cap_layer] if pc[:cap_layer]
        end

        merged_any = false
        [[s_a, pc[:existed_a]], [s_b, pc[:existed_b]]].each do |st, existed|
          next unless st && st.valid?

          if st.faces.size == 2 && st.faces[0].normal.samedirection?(st.faces[1].normal)
            entities.erase_entities(st)
            merged_any = true
          elsif !existed
            keep_cap_stubs << st
          end
        end

        # Only tag standalone cap wedge faces (never tag if merged into an original wall face!)
        cap_wedge_faces << wf if !merged_any && wf && wf.valid?
      end

      dangling = orig_verts.select(&:valid?).flat_map(&:edges).uniq.select { |ed| ed.valid? && ed.faces.empty? }
      entities.erase_entities(dangling) unless dangling.empty?

      # Step 3b: Guarantee surviving faces exist & retain original material/normal
      face_records.each_value do |rec|
        next unless rec[:is_outer]

        rails = rec[:rails].select(&:valid?)
        next if rails.empty?

        if rails.any? { |r| r.faces.empty? }
          rails.each { |r| r.find_faces if r.valid? && r.faces.empty? }
        end

        rails.flat_map(&:faces).uniq.each do |sf|
          next unless sf.valid? && sf.normal.parallel?(rec[:normal])

          sf.reverse! if sf.normal.dot(rec[:normal]) < 0
          sf.material = rec[:mat]
          sf.back_material = rec[:bmat]
          sf.layer = rec[:layer]
        end
      end

      # Step 4: Build interior longitudinal edges, rib edges, and bevel strip faces
      mid_edges = []
      rib_edges = []
      strip_faces = []

      edge_info.each do |eid, info|
        pts0 = end_pts[[eid, info[:v0].object_id]][:pts]
        pts1 = end_pts[[eid, info[:v1].object_id]][:pts]
        props = saved_props[eid]

        long_edges = [rail_a_edges[eid]]
        (1...seg_count).each do |k|
          me = entities.add_line(pts0[k], pts1[k])
          raise 'Couldn’t create the bevel segments.' unless me

          mid_edges << me
          long_edges << me
        end
        long_edges << rail_b_edges[eid]

        ribs_0 = (0...seg_count).map { |k| entities.add_line(pts0[k], pts0[k + 1]) }
        ribs_1 = (0...seg_count).map { |k| entities.add_line(pts1[k], pts1[k + 1]) }
        rib_edges.concat(ribs_0.compact, ribs_1.compact)

        edge_strip = []
        (0...seg_count).each do |k|
          qf = entities.add_face([long_edges[k], ribs_1[k], long_edges[k + 1], ribs_0[k]])
          raise 'Couldn’t create the bevel faces.' unless qf

          edge_strip << qf
        end

        # Align strip face normals consistently with surviving fA (or fB)
        ra = rail_a_edges[eid]
        rb = rail_b_edges[eid]
        fa_rem = ra.valid? ? ra.faces.find { |f| !edge_strip.include?(f) } : nil
        if fa_rem
          edge_strip[0].reverse! if ra.reversed_in?(edge_strip[0]) == ra.reversed_in?(fa_rem)
          (1...edge_strip.size).each do |k|
            sh = long_edges[k]
            edge_strip[k].reverse! if sh.reversed_in?(edge_strip[k]) == sh.reversed_in?(edge_strip[k - 1])
          end
        else
          fb_rem = rb.valid? ? rb.faces.find { |f| !edge_strip.include?(f) } : nil
          if fb_rem && rb.reversed_in?(edge_strip.last) == rb.reversed_in?(fb_rem)
            edge_strip.last.reverse!
          end
          (edge_strip.size - 2).downto(0) do |k|
            sh = long_edges[k + 1]
            edge_strip[k].reverse! if sh.reversed_in?(edge_strip[k]) == sh.reversed_in?(edge_strip[k + 1])
          end
        end

        edge_strip.each do |qf|
          qf.material = props[:mat]
          qf.back_material = props[:bmat]
          qf.layer = props[:layer]
          tag_entity(qf, bevel_id, 'strip')
        end
        strip_faces.concat(edge_strip)
      end

      # Step 5: Build 3-way corner patches
      patch_faces = []
      patch_edges = []
      comp[:patches_3way].each do |patch|
        grid = patch[:grid]
        ref_face = patch[:faces].find(&:valid?)
        p_mat = ref_face ? ref_face.material : nil
        p_bmat = ref_face ? ref_face.back_material : nil
        p_layer = ref_face ? ref_face.layer : nil

        (0...seg_count).each do |row|
          upper = grid[row]
          lower = grid[row + 1]
          (0..row).each do |col|
            # Up-pointing triangle: (upper[col], lower[col], lower[col+1])
            e_a = entities.add_line(upper[col], lower[col])
            e_b = entities.add_line(lower[col], lower[col + 1])
            e_c = entities.add_line(lower[col + 1], upper[col])
            patch_edges.push(e_a, e_b, e_c)
            tf = entities.add_face([e_a, e_b, e_c])
            if tf
              patch_faces << tf
              tf.material = p_mat
              tf.back_material = p_bmat
              tf.layer = p_layer
            end

            if col < row
              # Down-pointing triangle: (upper[col], lower[col+1], upper[col+1])
              d_a = entities.add_line(upper[col], lower[col + 1])
              d_b = entities.add_line(lower[col + 1], upper[col + 1])
              d_c = entities.add_line(upper[col + 1], upper[col])
              patch_edges.push(d_a, d_b, d_c)
              tf2 = entities.add_face([d_a, d_b, d_c])
              if tf2
                patch_faces << tf2
                tf2.material = p_mat
                tf2.back_material = p_bmat
                tf2.layer = p_layer
              end
            end
          end
        end
      end

      # Align 3-way patch face normals via BFS from neighboring strip faces
      patch_set = {}
      patch_faces.each { |pf| patch_set[pf.object_id] = pf if pf.valid? }
      aligned = {}
      bfs = []

      patch_faces.each do |pf|
        next unless pf.valid?

        pf.edges.each do |ed|
          sf = ed.faces.find { |f| strip_faces.include?(f) }
          next unless sf

          pf.reverse! if ed.reversed_in?(pf) == ed.reversed_in?(sf)
          aligned[pf.object_id] = true
          bfs << pf
          break
        end
      end

      while !bfs.empty?
        curr = bfs.shift
        curr.edges.each do |ed|
          ed.faces.each do |nf|
            next unless patch_set.key?(nf.object_id) && !aligned[nf.object_id]

            nf.reverse! if ed.reversed_in?(nf) == ed.reversed_in?(curr)
            aligned[nf.object_id] = true
            bfs << nf
          end
        end
      end

      patch_faces.each { |pf| tag_entity(pf, bevel_id, 'patch') if pf.valid? }

      # Step 6: Soften/smooth interior edges for Round & Cove
      if style != 'chamfer'
        mid_edges.uniq.select(&:valid?).each do |ed|
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        end

        # Soften ribs along smooth curve turns & inside 3-way patches
        rib_edges.uniq.select(&:valid?).each do |ed|
          faces = ed.faces.select { |f| strip_faces.include?(f) || patch_faces.include?(f) }
          if faces.size == 2 && faces[0].normal.angle_between(faces[1].normal) < 0.75
            ed.soft = true
            ed.smooth = true
            ed.casts_shadows = true
          end
        end

        patch_edges.uniq.select(&:valid?).each do |ed|
          if ed.faces.all? { |f| patch_faces.include?(f) }
            ed.soft = true
            ed.smooth = true
            ed.casts_shadows = true
          end
        end

        if entities.respond_to?(:weld)
          ra_list = rail_a_edges.values.select(&:valid?)
          rb_list = rail_b_edges.values.select(&:valid?)
          entities.weld(ra_list) if ra_list.size > 1
          entities.weld(rb_list) if rb_list.size > 1
        end
      end

      # Step 5: Close any end-cap face that SketchUp failed to re-split.
      # On faceted (curved) walls the cap arc sometimes doesn't split the cap face; erasing the
      # corner stubs then deletes the whole cap and leaves a hole at the end of the bevel.
      heal_cap_holes(entities, cap_props)

      # Tag all generated edges
      rail_a_edges.each do |eid, ed|
        tag_entity(ed, bevel_id, 'rail_a')
        ed.set_attribute(DICT_ENTITY, 'orig_idx', edge_to_orig_idx[eid]) if ed && ed.valid?
      end
      rail_b_edges.each do |eid, ed|
        tag_entity(ed, bevel_id, 'rail_b')
        ed.set_attribute(DICT_ENTITY, 'orig_idx', edge_to_orig_idx[eid]) if ed && ed.valid?
      end
      mid_edges.uniq.each { |ed| tag_entity(ed, bevel_id, 'mid') }
      rib_edges.uniq.each { |ed| tag_entity(ed, bevel_id, 'rib') }
      cap_arcs.uniq.each { |ed| tag_entity(ed, bevel_id, 'cap_arc') }
      keep_cap_stubs.uniq.each { |ed| tag_entity(ed, bevel_id, 'cap_stub') }
      cap_wedge_faces.uniq.each { |wf| tag_entity(wf, bevel_id, 'cap_wedge') }
      patch_edges.uniq.each do |ed|
        next unless ed && ed.valid?
        next if ed.get_attribute(DICT_ENTITY, 'bevel_id') == bevel_id

        tag_entity(ed, bevel_id, 'patch_edge')
      end

      store_record(entities, {
        'id' => bevel_id,
        'radius' => radius.to_f,
        'segments' => seg_count,
        'style' => style,
        'convex' => plan[:convex_default],
        'max_radius' => plan[:max_radius].to_f,
        'orig_pts' => orig_pts_arr,
        'orig_edges' => orig_edge_pairs
      })

      bevel_id
    end

    # Re-create missing faces bounded by cap arcs (edges left with a single face) and orient them
    # consistently with their neighbours so the solid stays closed.
    def heal_cap_holes(entities, cap_props)
      cap_props.each do |cp|
        created = []
        cp[:arcs].each do |ed|
          next unless ed && ed.valid? && ed.faces.size == 1

          before = ed.faces.dup
          ed.find_faces
          created.concat(ed.faces - before) if ed.valid?
        end
        created.uniq.select(&:valid?).each do |nf|
          ref = nf.edges.find { |e| e.faces.size == 2 && !created.include?((e.faces - [nf]).first) }
          if ref
            other = (ref.faces - [nf]).first
            nf.reverse! if ref.reversed_in?(nf) == ref.reversed_in?(other)
          end
          nf.material = cp[:mat] if cp[:mat]
          nf.back_material = cp[:bmat] if cp[:bmat]
          nf.layer = cp[:layer] if cp[:layer]
        end
      end
    rescue StandardError
      nil
    end

    def restore_bevel(entities, bevel_id)
      record = fetch_record(entities, bevel_id)
      raise 'Saved bevel data not found.' unless record

      items = bevel_entities(entities, bevel_id)
      all_bevel_faces = items[:faces]
      edges = items[:edges]

      rail_a = edges.select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'rail_a' }
      rail_b = edges.select { |ed| ed.get_attribute(DICT_ENTITY, 'role') == 'rail_b' }

      orig_pts = record['orig_pts'].map { |a| Geom::Point3d.new(*a) }
      orig_pairs = record['orig_edges']

      # Snapshot surviving neighboring faces on Side A & Side B before modifying
      fa_map = {}
      rail_a.each do |ra|
        f = (ra.faces - all_bevel_faces).first
        fa_map[ra] = f ? { mat: f.material, bmat: f.back_material, layer: f.layer, normal: f.normal } : nil
      end
      fb_map = {}
      rail_b.each do |rb|
        f = (rb.faces - all_bevel_faces).first
        fb_map[rb] = f ? { mat: f.material, bmat: f.back_material, layer: f.layer, normal: f.normal } : nil
      end

      # Draw original sharp edges
      orig_pairs.each do |i0, i1|
        entities.add_line(orig_pts[i0], orig_pts[i1])
      end

      # Helper to match each rail edge's endpoints to its original edge endpoints
      find_matching_orig = lambda do |rail_ed|
        p0 = rail_ed.start.position
        p1 = rail_ed.end.position
        oidx = rail_ed.get_attribute(DICT_ENTITY, 'orig_idx')
        if oidx.is_a?(Integer) && orig_pairs[oidx]
          i0, i1 = orig_pairs[oidx]
          op0 = orig_pts[i0]
          op1 = orig_pts[i1]
          return (p0.distance(op0) + p1.distance(op1)) <= (p0.distance(op1) + p1.distance(op0)) ? [op0, op1] : [op1, op0]
        end

        best = nil
        best_score = Float::INFINITY
        orig_pairs.each do |i0, i1|
          op0 = orig_pts[i0]
          op1 = orig_pts[i1]
          d_same = p0.distance(op0) + p1.distance(op1)
          d_flip = p0.distance(op1) + p1.distance(op0)
          score = [d_same, d_flip].min
          if score < best_score
            best_score = score
            best = d_same <= d_flip ? [op0, op1] : [op1, op0]
          end
        end
        best
      end

      bridge_a = []
      bridge_b = []

      # Rebuild original sharp strips on fA and fB for both convex & concave bevels
      rail_a.each do |ra|
        next unless ra.valid?
        match = find_matching_orig.call(ra)
        next unless match

        b0 = entities.add_line(ra.start.position, match[0])
        b1 = entities.add_line(ra.end.position, match[1])
        oe = entities.add_line(match[0], match[1])
        bridge_a.push(b0, b1)
        props = fa_map[ra]
        if props && b0 && b1 && oe
          nf = entities.add_face([ra, b1, oe, b0])
          if nf
            nf.reverse! if nf.normal.dot(props[:normal]) < 0
            nf.material = props[:mat]
            nf.back_material = props[:bmat]
            nf.layer = props[:layer]
          end
        end
      end

      rail_b.each do |rb|
        next unless rb.valid?
        match = find_matching_orig.call(rb)
        next unless match

        b0 = entities.add_line(rb.start.position, match[0])
        b1 = entities.add_line(rb.end.position, match[1])
        oe = entities.add_line(match[0], match[1])
        bridge_b.push(b0, b1)
        props = fb_map[rb]
        if props && b0 && b1 && oe
          nf = entities.add_face([rb, b1, oe, b0])
          if nf
            nf.reverse! if nf.normal.dot(props[:normal]) < 0
            nf.material = props[:mat]
            nf.back_material = props[:bmat]
            nf.layer = props[:layer]
          end
        end
      end

      # Erase all bevel geometry (keep bridge_a/bridge_b intact until coplanar cleanup below)
      keep_bridges = (bridge_a + bridge_b).compact.uniq
      to_erase = ((all_bevel_faces + edges) - keep_bridges).uniq.select(&:valid?)
      entities.erase_entities(to_erase) unless to_erase.empty?

      # Clean up coplanar interior bridge edges on merged faces (e.g. front_face)
      (bridge_a + bridge_b).uniq.compact.select(&:valid?).each do |be|
        next unless be.faces.size == 2 && be.faces[0].normal.parallel?(be.faces[1].normal)

        entities.erase_entities(be)
      end

      # Clean up any dangling edges
      dangling = (bridge_a + bridge_b).uniq.compact.select { |ed| ed.valid? && ed.faces.empty? }
      entities.erase_entities(dangling) unless dangling.empty?

      # Soften smooth wall ribs that connect smooth curve segments
      bridge_b.uniq.compact.select(&:valid?).each do |be|
        next unless be.faces.size == 2
        if be.faces[0].normal.angle_between(be.faces[1].normal) < 0.75
          be.soft = true
          be.smooth = true
        end
      end

      delete_record(entities, bevel_id)

      # Re-locate restored edges in case face merges recreated references
      orig_pairs.map do |i0, i1|
        p0 = orig_pts[i0]
        p1 = orig_pts[i1]
        entities.grep(Sketchup::Edge).find do |ed|
          ed.valid? && (
            (ed.start.position.distance(p0) < 1.0e-3 && ed.end.position.distance(p1) < 1.0e-3) ||
            (ed.end.position.distance(p0) < 1.0e-3 && ed.start.position.distance(p1) < 1.0e-3)
          )
        end
      end.compact
    end

    def update_bevel(entities, bevel_id, radius, segments, style)
      restored_edges = restore_bevel(entities, bevel_id)
      plan = analyze_selection(restored_edges)
      raise 'The restored geometry can’t be beveled again.' unless plan

      apply_bevel(entities, plan, radius, segments, style, existing_bevel_id: bevel_id)
    end
  end
end

