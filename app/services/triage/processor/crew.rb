require "set"

module Triage
  module Processor
    # what the workers of one processor share; drain: no new claims, stop: stop now. Not for trap handlers.
    class Crew
      Slot = Struct.new(:lock, :done, :value)
      private_constant :Slot

      attr_reader :drain, :stop

      def initialize(drain: Lineage::Processor::StopFlag.new, stop: Lineage::Processor::StopFlag.new)
        @drain = drain
        @stop = stop
        @mutex = Mutex.new
        @exclusive = Mutex.new
        @counts = Hash.new(0)
        @seen = Set.new
        @slots = {}
        @in_use = Set.new
      end

      def bump(name) = @mutex.synchronize { @counts[name] += 1 }
      def reset(name) = @mutex.synchronize { @counts[name] = 0 }
      def first?(key) = @mutex.synchronize { !@seen.add?(key).nil? }

      # a raised error is not kept: the next call runs the block again
      def once(key)
        slot = @mutex.synchronize { @slots[key] ||= Slot.new(Mutex.new, false, nil) }
        slot.lock.synchronize do
          unless slot.done
            slot.value = yield
            slot.done = true
          end
          slot.value
        end
      end

      def exclusively(&) = @exclusive.synchronize(&)

      def use(dir)
        @mutex.synchronize { @in_use << File.expand_path(dir) }
        nil
      end

      def release(dir)
        @mutex.synchronize { @in_use.delete(File.expand_path(dir)) }
        nil
      end

      def in_use?(dir) = @mutex.synchronize { @in_use.include?(File.expand_path(dir)) }
    end
  end
end
