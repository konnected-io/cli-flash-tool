require 'yaml'

class Config
  def initialize
    YAML.load_file(File.join(File.dirname(__FILE__), '..', 'config.yaml')).each do |k,v|
      define_singleton_method(k.to_sym) { v.is_a?(Hash) ? v.with_indifferent_access : v }
    end
  end

  # A setting that isn't in config.yaml is simply off.
  def method_missing(name, *args)
    args.empty? && !name.to_s.end_with?('=', '!') ? nil : super
  end
end
