require 'nio'
require_relative 'log'

module TradersPost
  module Relay
    # Serves the connections of all devices on one thread, so that a device costs little and a slow one holds up nobody.
    # It starts with the first device. Nothing that waits belongs here.
    # @api private
    class Sockets
      LONGEST_STOP = 3

      def initialize(log)
        @log = log
        @lock = Mutex.new
        @todo = Thread::Queue.new
        @devices = {}.compare_by_identity
        @timers = []
      end

      def size
        @devices.size
      end

      # Does something on the thread of the devices.
      def soon(&todo)
        @lock.synchronize { @thread ||= begin_serving }
        @todo << todo
        @selector.wakeup
      end

      # Does it there after so many seconds.
      def after(seconds, &todo)
        soon { @timers << [now + seconds, todo] }
      end

      def add(device, io)
        soon do
          @devices[device] = true
          guard(device) { device.open(@selector.register(io, :r)) }
        end
      end

      # It has something to send, or is to end.
      def wake(device)
        soon { guard(device) { device.flush } if @devices.key?(device) }
      end

      def remove(device)
        @devices.delete(device)
      end

      # Disconnects all of them, and returns when they know.
      def stop
        return unless @thread

        soon do
          @stopping = true
          @devices.each_key { |device| device.finish(Device::RESTART, 'going_away') }
        end
        @thread.join(LONGEST_STOP)
      end

      private

      def begin_serving
        @selector = NIO::Selector.new
        @looked = now
        Thread.new { turn until @stopping && @devices.empty? }
      end

      def turn
        @selector.select(wait) { |monitor| guard(monitor.value) { monitor.value.ready } }
        @todo.size.times { safely(&@todo.pop) }
        due, @timers = @timers.partition { |at, _| at <= now }
        due.each { |one| safely(&one.last) }
        return if now - @looked < 1

        @looked = now
        all = @devices.keys # a look can end one
        all.each { |device| guard(device) { device.look } }
      rescue StandardError => e
        @log.error("The thread of the devices failed: #{Log.describe(e)}")
      end

      def wait
        return 0 unless @todo.empty?

        [1, *@timers.map { |at, _| at - now }].min.clamp(0, 1)
      end

      # What goes wrong with one device ends that one alone.
      def guard(device)
        yield
      rescue StandardError => e
        unless e.is_a?(IOError) || e.is_a?(SystemCallError) # the device is gone
          @log.error("A device was disconnected: #{Log.describe(e)}")
        end
        safely { device.gone }
      end

      def safely
        yield
      rescue StandardError => e
        @log.error("Something failed on the thread of the devices: #{Log.describe(e)}")
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
