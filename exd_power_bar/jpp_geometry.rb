require 'sketchup.rb'
require 'json'

module EXDPowerBar
  module JppGeometry
    extend self

    DICT_ENTITY = 'DantaJPP'.freeze
    DICT_STORE  = 'DantaJPPs'.freeze
    MIN_DIST    = 0.002 # inches (~0.05 mm)

    # Collect connected smooth surface (walking across soft/smooth edges)
    def collect_surface(seed_face)
      return [] unless seed_face && seed_face.valid?

      visited = { seed_face.object_id => seed_face }
      queue = [seed_face]
      while !queue.empty? && visited.size < 2000
        f = queue.shift
        f.edges.each do |ed|
          next unless ed.soft? || ed.smooth?

          ed.faces.each do |nf|
            next if visited[nf.object_id]

            visited[nf.object_id] = nf
            queue << nf
          end
        end
      end
      visited.values
    end

    # Solve regularized 3x3 linear system (A + eps*I) * x = b
    # where A = sum(n_i * n_i^T) and b = sum(d * n_i).
    def solve_joint_offset(normals, dist)
      return Geom::Vector3d.new(0, 0, 0) if normals.empty? || dist.abs < 1.0e-7

      # Deduplicate near-parallel normals so flat clusters don't skew weighting
      unique_n = []
      normals.each do |n|
        next if unique_n.any? { |u| u.dot(n) > 0.9999 }

        unique_n << n
      end

      if unique_n.size == 1
        return Geom::Vector3d.new(
          unique_n[0].x * dist,
          unique_n[0].y * dist,
          unique_n[0].z * dist
        )
      end

      # 3x3 symmetric matrix A + eps*I
      eps = 1.0e-5
      a00 = eps; a01 = 0.0; a02 = 0.0
      a11 = eps; a12 = 0.0; a22 = eps
      b0 = 0.0; b1 = 0.0; b2 = 0.0

      unique_n.each do |n|
        a00 += n.x * n.x
        a01 += n.x * n.y
        a02 += n.x * n.z
        a11 += n.y * n.y
        a12 += n.y * n.z
        a22 += n.z * n.z
        b0 += n.x * dist
        b1 += n.y * dist
        b2 += n.z * dist
      end

      # Cofactors for symmetric 3x3 inverse
      c00 = a11 * a22 - a12 * a12
      c01 = a02 * a12 - a01 * a22
      c02 = a01 * a12 - a02 * a11
      c11 = a00 * a22 - a02 * a02
      c12 = a01 * a02 - a00 * a12
      c22 = a00 * a11 - a01 * a01

      det = a00 * c00 + a01 * c01 + a02 * c02
      avg = unique_n.reduce(Geom::Vector3d.new(0, 0, 0)) { |acc, n| acc + n }
      fallback_dir = avg.length > 1.0e-6 ? avg.normalize : unique_n.first

      if det.abs < 1.0e-12
        return Geom::Vector3d.new(fallback_dir.x * dist, fallback_dir.y * dist, fallback_dir.z * dist)
      end

      x = (c00 * b0 + c01 * b1 + c02 * b2) / det
      y = (c01 * b0 + c11 * b1 + c12 * b2) / det
      z = (c02 * b0 + c12 * b1 + c22 * b2) / det
      vec = Geom::Vector3d.new(x, y, z)

      # Clamp extreme acute spikes (> 2.5x distance)
      max_len = dist.abs * 2.5
      if vec.length > max_len
        vec.length = max_len
      end
      vec
    end

    def analyze_faces(raw_faces)
      faces = raw_faces.grep(Sketchup::Face).uniq.select(&:valid?)
      return nil if faces.empty?

      face_set = {}
      faces.each { |f| face_set[f.object_id] = true }

      vert_faces = Hash.new { |h, k| h[k] = [] }
      avg_normal = Geom::Vector3d.new(0, 0, 0)

      faces.each do |f|
        n = f.normal
        ar = f.area
        avg_normal += Geom::Vector3d.new(n.x * ar, n.y * ar, n.z * ar)
        f.vertices.each { |v| vert_faces[v] << f }
      end
      avg_normal = avg_normal.length > 1.0e-6 ? avg_normal.normalize : faces.first.normal

      # Perimeter edges (edges belonging to only 1 selected face) vs all edges
      edge_faces = Hash.new { |h, k| h[k] = [] }
      faces.each do |f|
        f.edges.each { |ed| edge_faces[ed] << f }
      end

      contour_edges = edge_faces.select { |_, arr| arr.size == 1 }.keys
      all_edges = edge_faces.keys

      {
        faces: faces,
        face_set: face_set,
        vert_faces: vert_faces,
        edge_faces: edge_faces,
        contour_edges: contour_edges,
        all_edges: all_edges,
        avg_normal: avg_normal
      }
    end

    def resolve_vector_dir(plan, vec_axis)
      case vec_axis.to_s
      when 'x' then Geom::Vector3d.new(1, 0, 0)
      when 'y' then Geom::Vector3d.new(0, 1, 0)
      when 'z' then Geom::Vector3d.new(0, 0, 1)
      else plan[:avg_normal]
      end
    end

    def compute_preview(plan, dist, jpp_mode, vec_axis, borders)
      d = dist.to_f
      raise 'Jarak Push/Pull tidak boleh 0.' if d.abs < MIN_DIST

      mode = jpp_mode.to_s
      vdir = resolve_vector_dir(plan, vec_axis)

      # Compute displaced positions
      # For :normal mode, each (face, vertex) has its own displaced point; for others, per vertex.
      vert_disp = {}
      if mode == 'joint'
        plan[:vert_faces].each do |v, flist|
          normals = flist.map(&:normal)
          disp = solve_joint_offset(normals, d)
          vert_disp[v.object_id] = v.position.offset(disp)
        end
      elsif mode == 'vector' || mode == 'follow'
        vec = mode == 'vector' ? Geom::Vector3d.new(vdir.x * d, vdir.y * d, vdir.z * d) : Geom::Vector3d.new(plan[:avg_normal].x * d, plan[:avg_normal].y * d, plan[:avg_normal].z * d)
        plan[:vert_faces].each_key do |v|
          vert_disp[v.object_id] = v.position.offset(vec)
        end
      end

      face_data = plan[:faces].map do |f|
        outer = ordered_loop_pts(f.outer_loop, f.normal)
        holes = (f.loops - [f.outer_loop]).map { |lp| ordered_loop_pts(lp, f.normal) }

        new_pt_for = lambda do |v|
          if mode == 'normal'
            v.position.offset(f.normal, d)
          else
            vert_disp[v.object_id]
          end
        end

        outer_new = outer.map { |v| new_pt_for.call(v) }
        holes_new = holes.map { |h| h.map { |v| new_pt_for.call(v) } }

        {
          face: f,
          outer_verts: outer,
          outer_orig: outer.map(&:position),
          outer_new: outer_new,
          holes_orig: holes.map { |h| h.map(&:position) },
          holes_new: holes_new
        }
      end

      wall_quads = []
      if borders.to_s != 'none'
        target_edges = (borders.to_s == 'grid' || mode == 'normal') ? plan[:all_edges] : plan[:contour_edges]
        target_edges.each do |ed|
          flist = plan[:edge_faces][ed]
          flist.each do |f|
            v0, v1 = ed.reversed_in?(f) ? [ed.end, ed.start] : [ed.start, ed.end]
            p0 = v0.position
            p1 = v1.position
            np0 = mode == 'normal' ? p0.offset(f.normal, d) : vert_disp[v0.object_id]
            np1 = mode == 'normal' ? p1.offset(f.normal, d) : vert_disp[v1.object_id]
            next if p0.distance(np0) < MIN_DIST && p1.distance(np1) < MIN_DIST

            wall_quads << {
              edge: ed,
              face: f,
              pts: d >= 0 ? [p0, p1, np1, np0] : [p1, p0, np0, np1],
              soft: ed.soft? || ed.smooth?
            }
          end
        end
      end

      {
        dist: d,
        mode: mode,
        face_data: face_data,
        wall_quads: wall_quads
      }
    end

    def ordered_loop_pts(loop, normal)
      verts = loop.vertices
      return verts if verts.size < 3

      pts = verts.map(&:position)
      p0 = pts.first
      winding = (1...(pts.size - 1)).sum { |i| (pts[i] - p0).cross(pts[i + 1] - p0).dot(normal) }
      winding < 0 ? verts.reverse : verts
    end

    def store_record(owner, record)
      owner.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(owner, jpp_id)
      raw = owner.get_attribute(DICT_STORE, jpp_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def delete_record(owner, jpp_id)
      dict = owner.attribute_dictionary(DICT_STORE, false)
      dict.delete_key(jpp_id) if dict
    end

    def find_jpp_at(entity)
      return nil unless entity && entity.valid?

      jpp_id = entity.get_attribute(DICT_ENTITY, 'jpp_id')
      return nil unless jpp_id.is_a?(String) && !jpp_id.empty?

      active = Sketchup.active_model.active_entities
      owner = active.parent
      rec = fetch_record(owner, jpp_id)
      return nil unless rec

      { jpp_id: jpp_id, record: rec, entities: active, entity: entity }
    end

    def jpp_entities(entities, jpp_id)
      faces = []
      edges = []
      entities.each do |ent|
        next unless ent.valid?
        next unless ent.get_attribute(DICT_ENTITY, 'jpp_id') == jpp_id

        if ent.is_a?(Sketchup::Face)
          faces << ent
        elsif ent.is_a?(Sketchup::Edge)
          edges << ent
        end
      end
      { faces: faces, edges: edges }
    end

    def tag_entity(ent, jpp_id, role)
      return unless ent && ent.valid?

      ent.set_attribute(DICT_ENTITY, 'jpp_id', jpp_id)
      ent.set_attribute(DICT_ENTITY, 'role', role)
    end

    def clean_loop_pts(pts)
      out = []
      pts.each do |pt|
        out << pt if out.empty? || pt.distance(out.last) >= 1.0e-3
      end
      out.pop if out.size > 1 && out.first.distance(out.last) < 1.0e-3
      out
    end

    def add_face_safe(entities, pts, target_normal, mat, bmat, layer)
      clean = clean_loop_pts(pts)
      return [] if clean.size < 3

      created = []
      begin
        f = entities.add_face(clean)
        if f && f.valid?
          f.reverse! if target_normal && target_normal.length > 1.0e-8 && f.normal.dot(target_normal) < 0
          f.material = mat
          f.back_material = bmat
          f.layer = layer
          created << f
        end
      rescue ArgumentError
        # Non-planar quad/polygon on curved offset: triangulate cleanly
        p0 = clean.first
        tri_edges = []
        (1...(clean.size - 1)).each do |i|
          tri = [p0, clean[i], clean[i + 1]]
          next if tri[0].distance(tri[1]) < 1.0e-3 || tri[1].distance(tri[2]) < 1.0e-3 || tri[2].distance(tri[0]) < 1.0e-3

          begin
            tf = entities.add_face(tri)
            if tf && tf.valid?
              tf.reverse! if target_normal && target_normal.length > 1.0e-8 && tf.normal.dot(target_normal) < 0
              tf.material = mat
              tf.back_material = bmat
              tf.layer = layer
              created << tf
              tri_edges.concat(tf.edges)
            end
          rescue ArgumentError
            nil
          end
        end
        tri_edges.uniq.each do |ed|
          next unless ed.valid?
          adj = ed.faces.select { |af| created.include?(af) }
          if adj.size == 2
            ed.soft = true
            ed.smooth = true
          end
        end
      end
      created
    end

    def create_face_with_holes(entities, outer_pts, holes_pts, target_normal, mat, bmat, layer)
      created = add_face_safe(entities, outer_pts, target_normal, mat, bmat, layer)
      return [] if created.empty?

      if created.size == 1 && !holes_pts.empty?
        f = created.first
        holes_pts.each do |hpts|
          clean_h = clean_loop_pts(hpts)
          next if clean_h.size < 3

          begin
            hf = entities.add_face(clean_h)
            hf.erase! if hf && hf.valid? && hf != f
          rescue ArgumentError
            nil
          end
        end
      end
      created.select(&:valid?)
    end

    def snapshot_faces(faces)
      faces.map do |f|
        outer = ordered_loop_pts(f.outer_loop, f.normal).map { |v| v.position.to_a }
        holes = (f.loops - [f.outer_loop]).map { |lp| ordered_loop_pts(lp, f.normal).map { |v| v.position.to_a } }
        {
          'outer' => outer,
          'holes' => holes,
          'normal' => f.normal.to_a,
          'mat' => f.material ? f.material.name : nil,
          'bmat' => f.back_material ? f.back_material.name : nil,
          'layer' => f.layer ? f.layer.name : nil
        }
      end
    end

    def apply_jpp(entities, plan, dist, jpp_mode, finishing, borders, vec_axis, make_group, existing_jpp_id: nil)
      comp = compute_preview(plan, dist, jpp_mode, vec_axis, borders)
      jpp_id = existing_jpp_id || "dj_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"
      finishing = finishing.to_s == 'offset' ? 'offset' : 'thicken'
      borders = %w[contour grid none].include?(borders.to_s) ? borders.to_s : 'contour'

      snap = snapshot_faces(plan[:faces])
      orig_props = {}
      plan[:faces].each do |f|
        orig_props[f.object_id] = {
          normal: f.normal,
          mat: f.material,
          bmat: f.back_material,
          layer: f.layer
        }
      end

      # Track soft original edges so offset surface preserves smoothness
      soft_edge_pairs = []
      plan[:all_edges].each do |ed|
        next unless ed.soft? || ed.smooth?

        soft_edge_pairs << [ed.start.object_id, ed.end.object_id]
      end

      if make_group
        grp = entities.add_group
        grp.name = 'EXD JPP'
        target_ents = grp.entities
      else
        target_ents = entities
      end

      created_faces = []
      created_edges = []

      # 1. If make_group && thicken, copy original faces inside group (reversed if d > 0)
      if make_group && finishing == 'thicken'
        comp[:face_data].each do |fd|
          props = orig_props[fd[:face].object_id]
          tnorm = comp[:dist] >= 0 ? props[:normal].reverse : props[:normal]
          bfs = create_face_with_holes(target_ents, fd[:outer_orig], fd[:holes_orig], tnorm, props[:mat], props[:bmat], props[:layer])
          created_faces.concat(bfs)
        end
      end

      # 2. Build offset faces
      offset_faces = []
      comp[:face_data].each do |fd|
        props = orig_props[fd[:face].object_id]
        tnorm = (finishing == 'thicken' && comp[:dist] < 0) ? props[:normal].reverse : props[:normal]
        ofs = create_face_with_holes(target_ents, fd[:outer_new], fd[:holes_new], tnorm, props[:mat], props[:bmat], props[:layer])
        offset_faces.concat(ofs)
        created_faces.concat(ofs)
      end

      # 3. Build border walls
      wall_faces = []
      comp[:wall_quads].each do |wq|
        props = orig_props[wq[:face].object_id]
        pts = wq[:pts]
        next if pts[0].distance(pts[1]) < MIN_DIST || pts[1].distance(pts[2]) < MIN_DIST

        expected_n = (pts[1] - pts[0]).cross(pts[2] - pts[0])
        wfs = add_face_safe(target_ents, pts, expected_n, props[:mat], props[:bmat], props[:layer])
        wall_faces.concat(wfs)
        created_faces.concat(wfs)
      end

      # 4. Handle in-place finishing when not grouped
      unless make_group
        if finishing == 'offset'
          orig_faces_to_erase = plan[:faces].select(&:valid?)
          interior_edges_to_erase = (plan[:all_edges] - plan[:contour_edges]).select(&:valid?)
          to_del = (orig_faces_to_erase + interior_edges_to_erase).uniq.select(&:valid?)
          entities.erase_entities(to_del) unless to_del.empty?
        elsif finishing == 'thicken' && comp[:dist] > 0
          plan[:faces].each do |f|
            f.reverse! if f.valid?
          end
        end
      end

      # 5. Soften/smooth interior offset edges that came from soft original edges, plus smooth wall ribs
      (offset_faces + wall_faces).each do |cf|
        next unless cf.valid?

        cf.edges.each do |ed|
          created_edges << ed
        end
      end
      created_edges.uniq!

      created_edges.each do |ed|
        next unless ed.valid?
        faces = ed.faces.select { |f| offset_faces.include?(f) || wall_faces.include?(f) }
        next unless faces.size == 2

        if ed.faces.all? { |f| offset_faces.include?(f) } && faces[0].normal.angle_between(faces[1].normal) < 0.85
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        elsif ed.faces.all? { |f| wall_faces.include?(f) } && faces[0].normal.angle_between(faces[1].normal) < 0.75
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        end
      end

      # 6. Tag for modular Edit / Reset
      rec = {
        'id' => jpp_id,
        'dist' => comp[:dist],
        'jpp_mode' => jpp_mode.to_s,
        'finishing' => finishing,
        'borders' => borders,
        'vec_axis' => vec_axis.to_s,
        'make_group' => !!make_group,
        'orig_faces' => snap
      }

      if make_group
        tag_entity(grp, jpp_id, 'group')
        store_record(entities.parent, rec)
      else
        created_faces.select(&:valid?).each { |f| tag_entity(f, jpp_id, 'face') }
        created_edges.select(&:valid?).each { |ed| tag_entity(ed, jpp_id, 'edge') }
        store_record(entities.parent, rec)
      end

      jpp_id
    end

    def restore_jpp(entities, jpp_id)
      owner = entities.parent
      record = fetch_record(owner, jpp_id)
      raise 'Data modular Joint Push Pull tidak ditemukan.' unless record

      model = Sketchup.active_model
      mats = model.materials
      layers = model.layers

      if record['make_group']
        grp = entities.grep(Sketchup::Group).find { |g| g.valid? && g.get_attribute(DICT_ENTITY, 'jpp_id') == jpp_id }
        entities.erase_entities(grp) if grp && grp.valid?

        # Locate or recreate original faces
        restored = find_or_recreate_orig_faces(entities, record['orig_faces'], mats, layers)
        delete_record(owner, jpp_id)
        return restored
      end

      items = jpp_entities(entities, jpp_id)
      to_erase_faces = items[:faces].select(&:valid?)
      entities.erase_entities(to_erase_faces) unless to_erase_faces.empty?

      # Only erase JPP edges that are now detached (preserve shared edges still bounding adjacent model faces)
      dangling = items[:edges].select { |ed| ed.valid? && ed.faces.empty? }
      entities.erase_entities(dangling) unless dangling.empty?

      restored = find_or_recreate_orig_faces(entities, record['orig_faces'], mats, layers)
      delete_record(owner, jpp_id)
      restored
    end

    def find_or_recreate_orig_faces(entities, snap_list, mats, layers)
      restored = []
      snap_list.each do |sf|
        outer_pts = sf['outer'].map { |a| Geom::Point3d.new(*a) }
        holes_pts = (sf['holes'] || []).map { |h| h.map { |a| Geom::Point3d.new(*a) } }
        norm = Geom::Vector3d.new(*sf['normal'])
        mat = sf['mat'] ? mats[sf['mat']] : nil
        bmat = sf['bmat'] ? mats[sf['bmat']] : nil
        lay = sf['layer'] ? layers[sf['layer']] : nil

        # Check if face already exists (e.g. from thicken mode)
        existing = entities.grep(Sketchup::Face).find do |f|
          next false unless f.valid?
          fpts = f.outer_loop.vertices.map(&:position)
          fpts.size == outer_pts.size && outer_pts.all? { |op| fpts.any? { |fp| fp.distance(op) < 1.0e-3 } }
        end

        if existing
          existing.reverse! if existing.normal.dot(norm) < 0
          existing.material = mat
          existing.back_material = bmat
          existing.layer = lay if lay
          restored << existing
        else
          nfs = create_face_with_holes(entities, outer_pts, holes_pts, norm, mat, bmat, lay)
          restored.concat(nfs)
        end
      end

      # Re-soften smooth edges between restored faces
      restored_set = {}
      restored.each { |f| restored_set[f.object_id] = true }
      restored.each do |f|
        next unless f.valid?

        f.edges.each do |ed|
          adj = ed.faces.select { |af| restored_set[af.object_id] }
          if adj.size == 2 && adj[0].normal.angle_between(adj[1].normal) < 0.85
            ed.soft = true
            ed.smooth = true
          end
        end
      end

      restored.select(&:valid?)
    end

    def update_jpp(entities, jpp_id, dist, jpp_mode, finishing, borders, vec_axis, make_group)
      restored_faces = restore_jpp(entities, jpp_id)
      plan = analyze_faces(restored_faces)
      raise 'Permukaan hasil restorasi tidak dapat diproses ulang.' unless plan

      apply_jpp(entities, plan, dist, jpp_mode, finishing, borders, vec_axis, make_group, existing_jpp_id: jpp_id)
    end
  end
end
