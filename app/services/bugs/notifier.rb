module Bugs
  module Notifier
    module_function

    def call(edit)
      Wiki::Notifier.call(edit, "bug")
    end
  end
end
