require 'sketchup.rb'
require_relative 'round_geometry'
require_relative 'bevel_geometry'
require_relative 'jpp_geometry'
require_relative 'bend_geometry'
require_relative 'dim_geometry'
require_relative 'composition_guides'
require_relative 'raster_tracer'
require_relative 'vector_geometry'
require_relative 'updater'
require_relative 'tool'

module EXDPowerBar
  extend self

  VERSION = '1.3.0'.freeze unless defined?(VERSION)
  @last_tab = 'round'

  def last_tab
    @last_tab
  end

  def last_tab=(tab)
    @last_tab = %w[round bevel jpp bend vector dim guides].include?(tab.to_s) ? tab.to_s : 'round'
  end

  def activate(tab = nil)
    model = Sketchup.active_model
    return unless model

    chosen = tab ? tab.to_s : @last_tab
    @last_tab = chosen if tab

    # Pakai ulang panel yang masih terbuka (standby) agar tidak muncul panel ganda.
    existing = @current_tool
    if existing && existing.respond_to?(:dialog_open?) && existing.dialog_open?
      model.select_tool(existing) unless existing.tool_active?
      existing.switch_tab(chosen) if tab
      return
    end

    @current_tool = Tool.new(chosen)
    model.select_tool(@current_tool)
  end

  def forget_tool(tool)
    @current_tool = nil if @current_tool.equal?(tool)
  end

  def reload
    load File.join(__dir__, 'round_geometry.rb')
    load File.join(__dir__, 'bevel_geometry.rb')
    load File.join(__dir__, 'jpp_geometry.rb')
    load File.join(__dir__, 'bend_geometry.rb')
    load File.join(__dir__, 'dim_geometry.rb')
    load File.join(__dir__, 'composition_guides.rb')
    load File.join(__dir__, 'raster_tracer.rb')
    load File.join(__dir__, 'vector_geometry.rb')
    load File.join(__dir__, 'updater.rb')
    load File.join(__dir__, 'tool.rb')
    load __FILE__
    true
  end

  unless file_loaded?(__FILE__)
    icons_dir = File.join(__dir__, 'icons')
    make_cmd = lambda do |title, tooltip, status, small, large, tab_arg|
      cmd = UI::Command.new(title) { activate(tab_arg) }
      cmd.tooltip = tooltip
      cmd.status_bar_text = status
      cmd.menu_text = title
      cmd.small_icon = small if small && File.exist?(small)
      cmd.large_icon = large if large && File.exist?(large)
      cmd
    end

    cmd_main = make_cmd.call(
      'EXD Power Bar',
      'EXD Power Bar',
      'Open EXD Power Bar. It picks the right tool from your selection.',
      File.join(icons_dir, 'exd_24.png'),
      File.join(icons_dir, 'exd_32.png'),
      nil
    )
    cmd_round = make_cmd.call(
      'EXD Round',
      'EXD Round corner',
      'Round, chamfer or cove the corner between two faces.',
      File.join(icons_dir, 'tab_round_24.png'),
      File.join(icons_dir, 'tab_round_32.png'),
      'round'
    )
    cmd_bevel = make_cmd.call(
      'EXD Bevel',
      'EXD Bevel (Round Edges & Loop)',
      'Round or chamfer solid edges, whole loops and 3-way corners.',
      File.join(icons_dir, 'tab_bevel_24.png'),
      File.join(icons_dir, 'tab_bevel_32.png'),
      'bevel'
    )
    cmd_jpp = make_cmd.call(
      'EXD Joint Push Pull',
      'EXD Joint Push Pull',
      'Push or thicken flat and curved faces as one piece.',
      File.join(icons_dir, 'tab_jpp_24.png'),
      File.join(icons_dir, 'tab_jpp_32.png'),
      'jpp'
    )
    cmd_bend = make_cmd.call(
      'EXD Bend',
      'EXD Bend (TrueBend)',
      'Bend a group or component by an exact angle.',
      File.join(icons_dir, 'tab_bend_24.png'),
      File.join(icons_dir, 'tab_bend_32.png'),
      'bend'
    )
    cmd_vec = make_cmd.call(
      'EXD Vector 3D',
      'EXD Vector 3D (SVG / PDF / AI / PNG / JPG)',
      'Turn an SVG, PDF, AI, PNG or JPG into a 3D object.',
      File.join(icons_dir, 'tab_vector_24.png'),
      File.join(icons_dir, 'tab_vector_32.png'),
      'vector'
    )
    cmd_dim = make_cmd.call(
      'EXD Measure',
      'EXD Measure (automatic dimensions)',
      'Add width, depth and height dimensions, a breakdown, or edge lengths.',
      File.join(icons_dir, 'tab_dim_24.png'),
      File.join(icons_dir, 'tab_dim_32.png'),
      'dim'
    )
    cmd_guides = make_cmd.call(
      'EXD Guides',
      'EXD Guides (Composition Guides & Safe Frame)',
      'Tampilkan grid komposisi (Rule of Thirds, Golden Ratio, Spiral) & rasio kamera.',
      File.join(icons_dir, 'tab_guides_24.png'),
      File.join(icons_dir, 'tab_guides_32.png'),
      'guides'
    )

    cmd_update = UI::Command.new('Update EXD Power Bar') { EXDPowerBar::Updater.run_toolbar_update }
    cmd_update.tooltip = 'Update EXD Power Bar'
    cmd_update.status_bar_text = 'Check for a new version and install it.'
    cmd_update.menu_text = 'Cek & Install Update'
    u24 = File.join(icons_dir, 'update_24.png')
    u32 = File.join(icons_dir, 'update_32.png')
    cmd_update.small_icon = u24 if File.exist?(u24)
    cmd_update.large_icon = u32 if File.exist?(u32)

    sub = UI.menu('Plugins').add_submenu('EXD Power Bar')
    sub.add_item(cmd_main)
    sub.add_separator
    sub.add_item(cmd_round)
    sub.add_item(cmd_bevel)
    sub.add_item(cmd_jpp)
    sub.add_item(cmd_bend)
    sub.add_item(cmd_vec)
    sub.add_item(cmd_dim)
    sub.add_item(cmd_guides)
    sub.add_separator
    sub.add_item(cmd_update)

    toolbar = UI::Toolbar.new('EXD Power Bar')
    toolbar.add_item(cmd_main)
    toolbar.add_separator
    toolbar.add_item(cmd_round)
    toolbar.add_item(cmd_bevel)
    toolbar.add_item(cmd_jpp)
    toolbar.add_item(cmd_bend)
    toolbar.add_item(cmd_vec)
    toolbar.add_item(cmd_dim)
    toolbar.add_item(cmd_guides)
    toolbar.add_separator
    toolbar.add_item(cmd_update)
    toolbar.restore

    file_loaded(__FILE__)
  end
end
