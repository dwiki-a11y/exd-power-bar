require 'sketchup.rb'
require 'extensions.rb'

module EXDPowerBar
  VERSION = '1.3.1'.freeze unless defined?(VERSION)

  unless file_loaded?(__FILE__)
    ext = SketchupExtension.new('EXD Power Bar', 'exd_power_bar/main')
    ext.version = VERSION
    ext.creator = 'EXD'
    ext.description = 'EXD Power Bar: round edges, push/pull curved faces, bend, import vectors, add dimensions and frame your shots.'
    Sketchup.register_extension(ext, true)
    file_loaded(__FILE__)
  end
end
