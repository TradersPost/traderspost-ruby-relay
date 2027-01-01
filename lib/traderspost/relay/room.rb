module TradersPost
  module Relay
    # How much this process can hold. Over that it refuses who is new, and the others go on. A process that reaches
    # what the system allows is worse off: it cannot answer anybody, and some versions of Ruby then stand still.
    # @api private
    class Room
      # Of what it may open, for devices. The rest is for the connections to TradersPost and the calls.
      FOR_DEVICES = 0.5
      # Threads that are not for people: the web server has up to 64.
      KEPT = 100
      FILES = 65_536

      # Each connection is an open file, and a system starts a program with few.
      def self.open_more_files
        few, most = Process.getrlimit(:NOFILE)
        Process.setrlimit(:NOFILE, FILES.clamp(few, most), most)
      rescue NotImplementedError, SystemCallError
        nil # then there are fewer devices
      end

      # @param threads [Integer] how many this process may have
      def initialize(threads = Room.threads)
        @threads = [threads - KEPT, threads / 2].max
      end

      def for_devices?(connected)
        # Asked late, as `listen` changes it.
        @devices ||= (Process.getrlimit(:NOFILE).first * FOR_DEVICES).to_i

        connected < @devices
      end

      # A person who is connected takes some threads.
      def for_people?
        Thread.list.size < @threads
      end

      # Small hosts allow a few hundred, as a limit of the user or of the container.
      def self.threads
        found = Dir['/sys/fs/cgroup/{pids.max,pids/pids.max}'].map { |file| File.read(file).to_i }
        [Process.getrlimit(:NPROC).first, *found.select(&:positive?)].min
      rescue NotImplementedError, SystemCallError
        1000
      end
    end
  end
end
