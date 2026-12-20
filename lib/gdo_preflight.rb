require_relative 'generic_preflight'

class GdoPreflight < GenericPreflight
  def self.firmwares 
    @filename
  end

  def start
    if @runner.config.flash
      return unless flash_firmware
    else
      return unless get_device_id
    end
    if @runner.config.preregister
      return unless preregister
    end
    if label_enabled?
      generate_label
      print_label
    end
    finish
  end

  def generate_label
    @bay.stage(:label, :run, "Generating label: #{@device_id}")
    label = Zebra::Zpl::Label.new(
      width:        203,
      length:       101,
      print_speed:  3
    )
  
    label << Zebra::Zpl::Text.new(
      data: modelnum,
      position: [20,20],
      font_size: Zebra::Zpl::FontSize::SIZE_2
    )
    label << Zebra::Zpl::Text.new(
        data:       "ID: #{@device_id}",
        position:   [20, 50],
        font_size:  Zebra::Zpl::FontSize::SIZE_1,
      )
  
    label << Zebra::Zpl::Text.new(
        data: "Batch: #{@batchnum || @runner.batchnum}",
        position: [20, 70],
        font_size: Zebra::Zpl::FontSize::SIZE_1
      )
  
    label << Zebra::Zpl::Datamatrix.new(
        data:             @device_id,
        position:         [150,20],
        symbol_height:     3
      )
  
    @label = label
  end

end
