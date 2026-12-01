require 'sketchup.rb'
require 'json'

module EXDPowerBar
  module BendGeometry
    extend self

    DICT_ENTITY = 'DantaBend'.freeze
    DICT_STORE  = 'DantaBends'.freeze
    MIN_ANGLE   = 0.5 # degrees

    def collect_vertices_and_bounds(entities)
      verts = []
      seen = {}
      bb = Geom::BoundingBox.new

      entities.grep(Sketchup::Edge).each do |ed|
        next unless ed.valid?

        [ed.start, ed.end].each do |v|
          next if seen[v.object_id]

          seen[v.object_id] = true
          verts << v
          bb.add(v.position)
        end
      end

      { verts: verts, bounds: bb }
    end

    def analyze_container(ent)
      return nil unless ent && ent.valid?
      return nil unless ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)

      ents = ent.is_a?(Sketchup::Group) ? ent.entities : ent.definition.entities
      data = collect_vertices_and_bounds(ents)
      return nil if data[:verts].empty?

      bb = data[:bounds]
      {
        entity: ent,
        entities: ents,
        bounds: bb,
        size_x: bb.width,
        size_y: bb.height,
        size_z: bb.depth
      }
    end

    # Map a local point (x, y, z) inside bounding box according to bend settings.
    # bend_plane: 'xy' (bend along X curving in Y), 'xz' (bend along X curving in Z),
    #             'yx' (bend along Y curving in X), 'yz' (bend along Y curving in Z)
    def map_point(pt, bb, angle_deg, bend_plane)
      ang_rad = angle_deg.to_f * Math::PI / 180.0
      return pt if ang_rad.abs < 1.0e-5

      x = pt.x; y = pt.y; z = pt.z
      case bend_plane.to_s
      when 'xz'
        u_min = bb.min.x; len = bb.width; ref = bb.min.z
        return pt if len < 1.0e-4

        u = (x - u_min) / len
        mid = u_min + len * 0.5
        r = len / ang_rad
        alpha = (u - 0.5) * ang_rad
        dz = z - ref
        rl = r - dz
        Geom::Point3d.new(mid + rl * Math.sin(alpha), y, ref + r - rl * Math.cos(alpha))
      when 'yx'
        u_min = bb.min.y; len = bb.height; ref = bb.min.x
        return pt if len < 1.0e-4

        u = (y - u_min) / len
        mid = u_min + len * 0.5
        r = len / ang_rad
        alpha = (u - 0.5) * ang_rad
        dx = x - ref
        rl = r - dx
        Geom::Point3d.new(ref + r - rl * Math.cos(alpha), mid + rl * Math.sin(alpha), z)
      when 'yz'
        u_min = bb.min.y; len = bb.height; ref = bb.min.z
        return pt if len < 1.0e-4

        u = (y - u_min) / len
        mid = u_min + len * 0.5
        r = len / ang_rad
        alpha = (u - 0.5) * ang_rad
        dz = z - ref
        rl = r - dz
        Geom::Point3d.new(x, mid + rl * Math.sin(alpha), ref + r - rl * Math.cos(alpha))
      else # 'xy' (bend along X curving in Y)
        u_min = bb.min.x; len = bb.width; ref = bb.min.y
        return pt if len < 1.0e-4

        u = (x - u_min) / len
        mid = u_min + len * 0.5
        r = len / ang_rad
        alpha = (u - 0.5) * ang_rad
        dy = y - ref
        rl = r - dy
        Geom::Point3d.new(mid + rl * Math.sin(alpha), ref + r - rl * Math.cos(alpha), z)
      end
    end

    def slice_along_axis(entities, bb, axis, segments)
      return if segments < 2

      pad = [bb.diagonal * 0.25, 1.0].max
      cutter = entities.add_group
      c_ents = cutter.entities

      (1...segments).each do |k|
        t = k.to_f / segments
        if axis == 'y'
          py = bb.min.y + bb.height * t
          pts = [
            [bb.min.x - pad, py, bb.min.z - pad],
            [bb.max.x + pad, py, bb.min.z - pad],
            [bb.max.x + pad, py, bb.max.z + pad],
            [bb.min.x - pad, py, bb.max.z + pad]
          ]
        else
          px = bb.min.x + bb.width * t
          pts = [
            [px, bb.min.y - pad, bb.min.z - pad],
            [px, bb.max.y + pad, bb.min.z - pad],
            [px, bb.max.y + pad, bb.max.z + pad],
            [px, bb.min.y - pad, bb.max.z + pad]
          ]
        end
        c_ents.add_face(pts)
      end

      existing_edges = {}
      entities.grep(Sketchup::Edge).each { |ed| existing_edges[ed.object_id] = true }

      entities.intersect_with(false, IDENTITY, entities, IDENTITY, false, [cutter])
      cutter.erase! if cutter.valid?

      # Soften/smooth slice edges created inside planar faces
      entities.grep(Sketchup::Edge).each do |ed|
        next unless ed.valid? && !existing_edges[ed.object_id]
        next unless ed.faces.size == 2

        if ed.faces[0].normal.parallel?(ed.faces[1].normal)
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        end
      end
    end

    def ordered_loop_pts(loop, normal)
      verts = loop.vertices
      return verts if verts.size < 3

      pts = verts.map(&:position)
      p0 = pts.first
      winding = (1...(pts.size - 1)).sum { |i| (pts[i] - p0).cross(pts[i + 1] - p0).dot(normal) }
      winding < 0 ? verts.reverse : verts
    end

    def snapshot_entities(entities)
      faces_snap = entities.grep(Sketchup::Face).select(&:valid?).map do |f|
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

      soft_edges = entities.grep(Sketchup::Edge).select { |ed| ed.valid? && (ed.soft? || ed.smooth?) }.map do |ed|
        [ed.start.position.to_a, ed.end.position.to_a]
      end

      loose_edges = entities.grep(Sketchup::Edge).select { |ed| ed.valid? && ed.faces.empty? }.map do |ed|
        [ed.start.position.to_a, ed.end.position.to_a]
      end

      { 'faces' => faces_snap, 'soft_edges' => soft_edges, 'loose_edges' => loose_edges }
    end

    def restore_from_snapshot(entities, snap)
      model = Sketchup.active_model
      mats = model.materials
      layers = model.layers

      entities.clear!

      (snap['faces'] || []).each do |sf|
        outer_pts = sf['outer'].map { |a| Geom::Point3d.new(*a) }
        next if outer_pts.size < 3

        f = entities.add_face(outer_pts)
        next unless f && f.valid?

        (sf['holes'] || []).each do |hp|
          hpts = hp.map { |a| Geom::Point3d.new(*a) }
          next if hpts.size < 3

          hf = entities.add_face(hpts)
          hf.erase! if hf && hf.valid? && hf != f
        end
        next unless f.valid?

        norm = Geom::Vector3d.new(*sf['normal'])
        f.reverse! if f.normal.dot(norm) < 0
        f.material = mats[sf['mat']] if sf['mat']
        f.back_material = mats[sf['bmat']] if sf['bmat']
        f.layer = layers[sf['layer']] if sf['layer'] && layers[sf['layer']]
      end

      (snap['loose_edges'] || []).each do |p0, p1|
        entities.add_line(Geom::Point3d.new(*p0), Geom::Point3d.new(*p1))
      end

      soft_pairs = (snap['soft_edges'] || []).map { |a, b| [Geom::Point3d.new(*a), Geom::Point3d.new(*b)] }
      unless soft_pairs.empty?
        entities.grep(Sketchup::Edge).each do |ed|
          next unless ed.valid?
          p0 = ed.start.position
          p1 = ed.end.position
          hit = soft_pairs.any? do |sa, sb|
            (p0.distance(sa) < 1.0e-3 && p1.distance(sb) < 1.0e-3) ||
              (p1.distance(sa) < 1.0e-3 && p0.distance(sb) < 1.0e-3)
          end
          if hit
            ed.soft = true
            ed.smooth = true
          end
        end
      end
    end

    def store_record(owner, record)
      owner.set_attribute(DICT_STORE, record['id'], record.to_json)
    end

    def fetch_record(owner, bend_id)
      raw = owner.get_attribute(DICT_STORE, bend_id)
      return nil unless raw.is_a?(String)

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def find_bend_at(entity)
      return nil unless entity && entity.valid?
      return nil unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)

      bend_id = entity.get_attribute(DICT_ENTITY, 'bend_id')
      return nil unless bend_id.is_a?(String) && !bend_id.empty?

      active = Sketchup.active_model.active_entities
      rec = fetch_record(active.parent, bend_id)
      return nil unless rec

      { bend_id: bend_id, record: rec, entity: entity }
    end

    def apply_bend(parent_entities, target_ent, angle_deg, segments, bend_plane, existing_bend_id: nil)
      raise 'Sudut lengkungan tidak boleh 0°.' if angle_deg.to_f.abs < MIN_ANGLE
      raise 'Pilih Group atau Component untuk dibengkokkan.' unless target_ent && target_ent.valid?

      if target_ent.is_a?(Sketchup::Group)
        target_ent.make_unique
        ents = target_ent.entities
      elsif target_ent.is_a?(Sketchup::ComponentInstance)
        target_ent.make_unique if target_ent.definition.count_used_instances > 1
        ents = target_ent.definition.entities
      else
        raise 'Objek harus berupa Group atau Component.'
      end

      bend_id = existing_bend_id || "dbend_#{(Time.now.to_f * 1000).to_i}_#{rand(100_000)}"
      owner = parent_entities.parent

      # If updating an existing bend, restore straight snapshot first
      if existing_bend_id
        old_rec = fetch_record(owner, existing_bend_id)
        if old_rec && old_rec['snapshot']
          restore_from_snapshot(ents, old_rec['snapshot'])
          snap = old_rec['snapshot']
        else
          snap = snapshot_entities(ents)
        end
      else
        snap = snapshot_entities(ents)
      end

      info = collect_vertices_and_bounds(ents)
      bb = info[:bounds]
      axis = bend_plane.to_s.start_with?('y') ? 'y' : 'x'
      span = axis == 'y' ? bb.height : bb.width
      raise 'Panjang objek pada sumbu lengkungan terlalu kecil.' if span < 0.01

      segs = segments.to_i.clamp(2, 48)

      slice_along_axis(ents, bb, axis, segs)

      sliced = collect_vertices_and_bounds(ents)
      verts = sliced[:verts]
      vecs = verts.map do |v|
        new_pt = map_point(v.position, bb, angle_deg, bend_plane)
        new_pt - v.position
      end

      ents.transform_by_vectors(verts, vecs) unless verts.empty?

      # Smooth vertical/cross edges at bend slices
      ents.grep(Sketchup::Edge).each do |ed|
        next unless ed.valid? && ed.faces.size == 2

        if ed.faces[0].normal.angle_between(ed.faces[1].normal) < 0.75
          ed.soft = true
          ed.smooth = true
          ed.casts_shadows = true
        end
      end

      target_ent.set_attribute(DICT_ENTITY, 'bend_id', bend_id)
      store_record(owner, {
        'id' => bend_id,
        'angle' => angle_deg.to_f,
        'segments' => segs,
        'bend_plane' => bend_plane.to_s,
        'snapshot' => snap
      })

      bend_id
    end

    def restore_bend(parent_entities, target_ent, bend_id)
      owner = parent_entities.parent
      rec = fetch_record(owner, bend_id)
      raise 'Data modular Bend tidak ditemukan.' unless rec && rec['snapshot']

      ents = target_ent.is_a?(Sketchup::Group) ? target_ent.entities : target_ent.definition.entities
      restore_from_snapshot(ents, rec['snapshot'])

      dict = target_ent.attribute_dictionary(DICT_ENTITY, false)
      dict.delete_key('bend_id') if dict
      sdict = owner.attribute_dictionary(DICT_STORE, false)
      sdict.delete_key(bend_id) if sdict
      target_ent
    end
  end
end
