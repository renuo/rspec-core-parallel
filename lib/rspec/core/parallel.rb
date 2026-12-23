require "rspec/core"
require_relative "parallel/version"

module RSpec
  module Core
    # Multi-process execution of a spec suite.
    #
    # The suite is loaded once in the main process, then forked into a pool
    # of workers which share the loaded code copy-on-write. Top-level example
    # groups (or parts of long ones) are dispatched dynamically to idle
    # workers, longest first. Workers stream every
    # reporter event back to the main process, which replays it against its
    # own copies of the examples, so formatters, `--only-failures`, profiling
    # and exit codes behave exactly as in a sequential run.
    #
    # Because every worker is a separate process, global state (constants,
    # stubs, `RSpec.configuration`, database connections...) is never shared
    # between concurrently running examples.
    #
    # @private
    module Parallel
      # @return [Array<Scheduler::Unit>, nil] the units of work to run in
      #   parallel, or nil when the groups must run sequentially.
      def self.units_for(configuration, world, example_groups)
        return nil unless configuration.parallel_workers.to_i > 1 && !configuration.dry_run?

        unless supported?
          RSpec.warning "Running specs in parallel requires `Process.fork`, which is not " \
                        "supported here: running them sequentially", call_site: nil
          return nil
        end

        require_components
        scheduler = Scheduler.new(configuration, world)
        units = scheduler.units(example_groups, configuration.parallel_workers.to_i)
        return nil unless units.size > 1

        configuration.reporter.message(announcement(scheduler, worker_count(configuration, units)))
        units
      end

      # Tells whether the run is scheduled with the run times of a previous
      # run, so that a cold run, e.g. on CI without a cached run times file,
      # is easy to spot.
      def self.announcement(scheduler, worker_count)
        paths = scheduler.run_times_paths.join(", ")
        run_times = if scheduler.run_times_count > 0
          "using the run times of #{scheduler.run_times_count} examples from #{paths}"
        elsif paths.empty?
          "without run times of a previous run"
        else
          "without run times of a previous run (none found in #{paths})"
        end
        "Running in #{worker_count} parallel workers, #{run_times}."
      end

      def self.worker_count(configuration, units)
        [configuration.parallel_workers.to_i, units.size].min
      end

      # Loaded only for parallel runs.
      def self.require_components
        %w[
          channel exception_serializer rails_integration simplecov_integration registry scheduler worker_reporter
          worker coordinator
        ].each do |file|
          require_relative "parallel/#{file}"
        end
      end

      # Runs the units in forked worker processes.
      #
      # @return [Boolean] whether all examples passed
      def self.run(configuration, world, units, reporter)
        passed = Coordinator.new(configuration, world, worker_count(configuration, units)).run(units, reporter)
        SimpleCovIntegration.after_workers
        persist_run_times(configuration, world)
        passed
      end

      def self.persist_run_times(configuration, world)
        return unless (path = configuration.parallel_run_times_file_path)

        ExampleStatusPersister.persist(world.all_examples, path)
      rescue SystemCallError => e
        RSpec.warning "Could not write example run times to #{path} (configured as " \
                      "`config.parallel_run_times_file_path`) due to a system error: " \
                      "#{e.inspect}.", call_site: nil
      end

      def self.supported?
        Process.respond_to?(:fork) && RUBY_ENGINE == "ruby" && !RSpec::Support::OS.windows?
      end

      # On small machines (CI runners, laptops) the database and the browsers
      # share the few cores with the workers, which wait on them: one worker
      # per logical CPU, hyper-threads included, runs the suite 15-35%
      # faster than one per physical core (measured on 2 cores/4 threads).
      # On bigger machines the cores are saturated and workers sharing a core
      # slow each other down, using more CPU time and memory for the same
      # wall time: one worker per physical core.
      LOGICAL_CPUS_FOR_SMALL_MACHINE = 8

      def self.default_worker_count
        require "etc"
        logical = Etc.nprocessors
        return logical if logical <= LOGICAL_CPUS_FOR_SMALL_MACHINE

        [logical, physical_core_count].compact.min
      end

      def self.physical_core_count
        siblings = Dir["/sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list"]
        return siblings.map { |path| File.read(path).strip }.uniq.size unless siblings.empty?

        return nil unless /darwin/.match?(RbConfig::CONFIG["host_os"])

        count = IO.popen(%w[sysctl -n hw.physicalcpu], err: File::NULL, &:read).to_i
        count if count > 0
      rescue SystemCallError, IOError
        nil
      end
    end
  end
end

# On macOS, system logging initialized before forking crashes in the workers. It
# reads this setting once, so it has to be set before anything logs.
ENV["OS_ACTIVITY_MODE"] ||= "disable" if RbConfig::CONFIG["host_os"].include?("darwin")

require_relative "parallel/core_ext"
