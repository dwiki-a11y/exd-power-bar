require 'sketchup.rb'
require 'extensions.rb'

module EXDPowerBar
  VERSION = '1.1.0'.freeze unless defined?(VERSION)

  unless file_loaded?(__FILE__)
    ext = SketchupExtension.new('EXD Power Bar', 'exd_power_bar/main')
    ext.version = VERSION
    ext.creator = 'EXD'
    ext.description = 'EXD Power Bar: Toolbar & suite modular SketchUp untuk Round, Bevel, Joint Push Pull, dan Vector 3D (SVG/PDF/AI).'
    Sketchup.register_extension(ext, true)
    file_loaded(__FILE__)
  end
end
