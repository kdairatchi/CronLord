module CronLord
  # Tickless scheduler: computes the next fire time for each enabled job,
  # sleeps until the earliest, spawns a runner fiber, and reschedules.
  #
  # Design:
  #   - `wakeup` channel is used to reinterrupt the sleep when jobs change.
  #   - Concurrency-per-job is enforced via an in-memory counter (`active`).
  #   - Bad cron expressions are logged and the job is skipped until touched.
  class Scheduler
    getter config : Config

    @active = Hash(String, Int32).new(0)
    @active_mu = Mutex.new
    # Gap B: per-job consecutive-failure counter. In-memory only — the
    # daemon is single-process, and after a restart we prefer to forgive
    # (not auto-disable on stale state).
    @failure_streak = Hash(String, Int32).new(0)
    @failure_mu = Mutex.new
    @wakeup = Channel(Nil).new(1)
    @stop = Channel(Nil).new(1)
    @running = false

    # Gap A: 15-minute cap on exponential retry wait.
    RETRY_BACKOFF_CAP_SEC = 900

    def initialize(@config : Config)
    end

    def kick
      select
      when @wakeup.send(nil)
        # queued
      else
        # already pending
      end
    end

    def stop
      @running = false
      select
      when @stop.send(nil)
      else
      end
    end

    def run
      @running = true
      STDERR.puts "[scheduler] started"
      while @running
        jobs = Job.all.select(&.enabled)
        now = Time.utc
        next_fire : Time? = nil
        plan = [] of {Job, Time}

        jobs.each do |job|
          cron = Cron.parse(job.schedule)
          fire = cron.next_after(now, job.location)
          next unless fire
          plan << {job, fire}
          next_fire = fire if next_fire.nil? || fire < next_fire
        rescue ex : Cron::ParseError
          STDERR.puts "[scheduler] invalid cron for job #{job.id}: #{ex.message}"
        rescue ex : ArgumentError
          STDERR.puts "[scheduler] invalid timezone for job #{job.id}: #{ex.message}"
        end

        if next_fire.nil?
          wait(30.seconds)
          next
        end

        delay = next_fire - Time.utc
        if delay.total_seconds > 0
          interrupted = wait(delay)
          next if interrupted
        end

        fire_moment = next_fire
        plan.each do |(job, fire)|
          next unless fire <= fire_moment + 1.second
          dispatch(job)
        end
      end
      STDERR.puts "[scheduler] stopped"
    end

    # Force a run right now, regardless of schedule. Returns the new Run id.
    def trigger_now(job : Job, trigger : String = "manual") : Run
      log_path = run_log_path(job)
      run = Run.create(job.id, log_path, trigger: trigger)
      if job.executor == "worker"
        STDERR.puts "[scheduler] queued #{job.id} for worker pool (run=#{run.id}, trigger=#{trigger})"
      else
        spawn execute(job, run)
      end
      run
    end

    private def dispatch(job : Job)
      active = @active_mu.synchronize { @active[job.id] }
      if active >= job.max_concurrent
        STDERR.puts "[scheduler] skip #{job.id} (concurrency #{active}/#{job.max_concurrent})"
        return
      end
      log_path = run_log_path(job)
      run = Run.create(job.id, log_path, trigger: "schedule")
      if job.executor == "worker"
        # Remote execution: leave the run in 'queued' for a worker to pick up
        # via /api/workers/lease. Don't spawn an in-process runner.
        STDERR.puts "[scheduler] queued #{job.id} for worker pool (run=#{run.id})"
      else
        spawn execute(job, run)
      end
    end

    private def execute(job : Job, run : Run)
      @active_mu.synchronize { @active[job.id] += 1 }
      run.mark_started
      buffer = LogBuffer.new(run.log_path)
      begin
        case job.kind
        when "shell"
          Runner::Shell.run(job, run, buffer)
        when "http"
          Runner::Http.run(job, run, buffer)
        when "claude"
          Runner::Claude.run(job, run, buffer, @config)
        when "llm"
          Runner::LLM.run(job, run, buffer, @config)
        else
          buffer.write("unsupported job kind '#{job.kind}'", :meta)
          run.mark_finished("fail", 127, "unsupported kind #{job.kind}")
        end
      rescue ex
        buffer.write("[runner error] #{ex.class}: #{ex.message}", :meta) rescue nil
        run.mark_finished("fail", nil, ex.message)
      ensure
        buffer.close rescue nil
        @active_mu.synchronize { @active[job.id] -= 1 }
        after_run(job, run)
      end
    end

    # Post-run hooks: webhook delivery, retry scheduling, dead-letter.
    private def after_run(job : Job, run : Run)
      Notifier.deliver(job, run)
      record_outcome(job, run)
      schedule_retry(job, run) if should_retry?(job, run)
    end

    # Gap B: track consecutive failures per job. On N in a row the job is
    # auto-disabled and an audit entry is written. Any success resets the
    # streak. Only terminal outcomes count; "cancelled" is neither failure
    # nor success for this purpose.
    private def record_outcome(job : Job, run : Run)
      case run.status
      when "success"
        @failure_mu.synchronize { @failure_streak.delete(job.id) }
      when "fail", "timeout"
        threshold = @config.dead_letter_threshold
        return if threshold <= 0
        streak = @failure_mu.synchronize do
          n = @failure_streak[job.id] + 1
          @failure_streak[job.id] = n
          n
        end
        if streak >= threshold
          DB.conn.exec("UPDATE jobs SET enabled=0 WHERE id=?", job.id)
          @failure_mu.synchronize { @failure_streak.delete(job.id) }
          Audit.write("job.dead_letter", actor: "scheduler", target: "job:#{job.id}",
            meta: {
              "streak"    => JSON::Any.new(streak.to_i64),
              "threshold" => JSON::Any.new(threshold.to_i64),
              "last_run"  => JSON::Any.new(run.id),
            })
          STDERR.puts "[scheduler] dead-letter job=#{job.id} after #{streak} consecutive failures (disabled)"
          @wakeup.send(nil) rescue nil
        end
      end
    end

    private def should_retry?(job : Job, run : Run) : Bool
      return false if job.retry_count <= 0
      return false if run.trigger.starts_with?("retry")
      return false if run.status == "success"
      run.attempt <= job.retry_count
    end

    private def schedule_retry(job : Job, prev : Run)
      attempt = prev.attempt + 1
      base = job.retry_delay_sec > 0 ? job.retry_delay_sec : 30
      # Gap A: delay = base * 2^(attempt-1) for exponential (cap 15m);
      # legacy "linear" jobs keep the flat delay they always had.
      delay_sec = if job.retry_backoff == "exponential"
                    shift = attempt - 1
                    shift = 20 if shift > 20 # overflow guard before capping
                    Math.min(base * (1 << shift), RETRY_BACKOFF_CAP_SEC)
                  else
                    base
                  end
      STDERR.puts "[scheduler] retry job=#{job.id} attempt=#{attempt} in=#{delay_sec}s (#{job.retry_backoff})"
      spawn do
        sleep delay_sec.seconds
        log_path = run_log_path(job)
        run = Run.create(job.id, log_path, trigger: "retry-#{attempt}")
        run.attempt = attempt
        DB.conn.exec("UPDATE runs SET attempt=? WHERE id=?", attempt, run.id)
        execute(job, run)
      end
    end

    # MED #1 defense-in-depth: the server layer should already have refused
    # a traversal-shaped job id (Server.valid_job_id?), but anything that
    # creates a job via another path (TOML file, grimoire, direct DB) could
    # bypass that check. Re-validate here and raise rather than clamp.
    class UnsafeLogPathError < Exception; end

    private def run_log_path(job : Job) : String
      unless Server.valid_job_id?(job.id)
        raise UnsafeLogPathError.new("job id #{job.id.inspect} is not a safe path segment")
      end
      stamp = Time.utc.to_s("%Y%m%d")
      base = File.expand_path(@config.log_dir)
      dir = File.join(base, job.id, stamp)
      resolved = File.expand_path(dir)
      # Guarantee the joined, expanded path is still inside log_dir.
      prefix = base.ends_with?(File::SEPARATOR) ? base : base + File::SEPARATOR
      unless resolved == base || resolved.starts_with?(prefix)
        raise UnsafeLogPathError.new("resolved log path #{resolved.inspect} escapes log_dir #{base.inspect}")
      end
      Dir.mkdir_p(dir)
      File.join(dir, "#{Time.utc.to_unix_ms}-#{Run.new_id[0, 8]}.log")
    end

    # Returns true if the wait was interrupted by `kick` (jobs changed).
    private def wait(duration : Time::Span) : Bool
      select
      when @wakeup.receive
        true
      when @stop.receive
        @running = false
        false
      when timeout(duration)
        false
      end
    end
  end
end
