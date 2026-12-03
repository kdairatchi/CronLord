require "kemal"
require "json"
require "ecr"
require "openssl/hmac"
require "uri/params"
require "base64"
require "crypto/subtle"
require "./grimoire_loader"

module CronLord
  # HTTP + WebSocket + server-rendered UI. The UI is intentionally simple -
  # server-rendered ECR + htmx - so that CronLord boots anywhere a single
  # binary can run, without a JS build step.
  class Server
    include ViewHelpers

    getter config : Config
    getter scheduler : Scheduler

    # Allowed shape for user-supplied job ids. The id is used verbatim as a
    # path segment under `log_dir` (and may appear in audit targets), so it
    # must not contain path separators, parent-dir hops, leading dots, or
    # characters a shell/CLI will mangle. Keep it to 1-128 alnum + `_.-` with
    # a non-dot first char; also reject literal `..` anywhere.
    VALID_JOB_ID_RE = /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/

    def self.valid_job_id?(id : String) : Bool
      return false if id.includes?("..")
      !!VALID_JOB_ID_RE.match(id)
    end

    def initialize(@config : Config, @scheduler : Scheduler)
    end

    def start
      configure_kemal
      install_api_routes
      install_html_routes
      Kemal.config.host_binding = @config.listen_host
      Kemal.config.port = @config.listen_port
      STDERR.puts "[server] http://#{@config.listen_host}:#{@config.listen_port}"
      Kemal.run
    end

    private def configure_kemal
      Kemal.config.shutdown_message = false
      Kemal.config.logging = false
      Kemal.config.public_folder = "public"
    end

    # ---------------------------------------------------------------- API ---

    private def install_api_routes
      cfg = @config
      sched = @scheduler

      get "/healthz" do |env|
        env.response.content_type = "application/json"
        {"status" => "ok", "version" => CronLord::VERSION}.to_json
      end

      get "/api/version" do |env|
        env.response.content_type = "application/json"
        {"version" => CronLord::VERSION}.to_json
      end

      get "/metrics" do |env|
        env.response.content_type = "text/plain; version=0.0.4"
        Metrics.render(sched)
      end

      get "/api/engines" do |env|
        next unless require_token(env, cfg)
        env.response.content_type = "application/json"
        engines = {} of String => Hash(String, String)
        engines["shell"] = {"kind" => "shell", "status" => "built-in"}
        engines["http"] = {"kind" => "http", "status" => "built-in"}
        engines["claude"] = {"kind" => "claude", "status" => "built-in",
                             "allowed_modes" => cfg.allowed_permission_modes.join(",")}
        cfg.llm_engines.each do |name, engine|
          engines["llm:#{name}"] = {
            "kind"  => "llm",
            "name"  => name,
            "url"   => engine.url,
            "model" => engine.model,
            "type"  => engine.kind,
          }
        end
        engines.to_json
      end

      get "/api/jobs" do |env|
        next unless require_token(env, cfg)
        env.response.content_type = "application/json"
        Job.all.to_json
      end

      get "/api/jobs/:id" do |env|
        next unless require_token(env, cfg)
        job = Job.find(env.params.url["id"])
        if job.nil?
          env.response.status_code = 404
          next({"error" => "not_found"}.to_json)
        end
        env.response.content_type = "application/json"
        job.to_json
      end

      post "/api/jobs" do |env|
        next unless require_token(env, cfg)
        payload = parse_body(env)
        next unless payload
        # Separate the two 400 cases so operators know whether to fix the id
        # or the missing fields.
        if (id_any = payload["id"]?) && (id_s = id_any.as_s?) && !Server.valid_job_id?(id_s)
          env.response.status_code = 400
          next({"error" => "invalid job id (must match /[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}/, no '..')"}.to_json)
        end
        job = build_job(payload)
        unless job
          env.response.status_code = 400
          next({"error" => "missing id/name/schedule/command"}.to_json)
        end
        existed = Job.find(job.id)
        job.upsert
        Audit.write(existed ? "job.update" : "job.create", actor: "api",
          target: "job:#{job.id}",
          meta: {"name" => JSON::Any.new(job.name), "kind" => JSON::Any.new(job.kind)})
        sched.kick
        env.response.content_type = "application/json"
        env.response.status_code = 201
        job.to_json
      end

      post "/api/jobs/:id/run" do |env|
        next unless require_token(env, cfg)
        job = Job.find(env.params.url["id"])
        if job.nil?
          env.response.status_code = 404
          next({"error" => "not_found"}.to_json)
        end
        run = sched.trigger_now(job, trigger: "api")
        Audit.write("job.run", actor: "api", target: "job:#{job.id}",
          meta: {"run_id" => JSON::Any.new(run.id)})
        env.response.content_type = "application/json"
        env.response.status_code = 202
        run.to_json
      end

      delete "/api/jobs/:id" do |env|
        next unless require_token(env, cfg)
        id = env.params.url["id"]
        deleted = Job.delete(id)
        if deleted
          Audit.write("job.delete", actor: "api", target: "job:#{id}")
          sched.kick
        end
        env.response.content_type = "application/json"
        {"deleted" => deleted}.to_json
      end

      get "/api/runs" do |env|
        next unless require_token(env, cfg)
        env.response.content_type = "application/json"
        Run.recent(
          job_id: env.params.query["job_id"]?,
          limit: env.params.query["limit"]?.try(&.to_i32) || 100,
        ).to_json
      end

      post "/api/runs/:id/cancel" do |env|
        next unless require_token(env, cfg)
        id = env.params.url["id"]
        run = Run.find(id)
        if run.nil?
          env.response.status_code = 404
          next({"error" => "not_found"}.to_json)
        end
        env.response.content_type = "application/json"
        env.response.status_code, body = apply_cancel(run)
        body.to_json
      end

      # SSE log tail; simple, proxy-friendly, works without extra JS libs.
      get "/api/runs/:id/log" do |env|
        next unless require_token(env, cfg)
        run = Run.recent(limit: 1000).find { |r| r.id == env.params.url["id"] }
        if run.nil?
          env.response.status_code = 404
          next "not_found"
        end
        stream_log(env, run)
      end

      # ---- worker protocol (HMAC-signed; bearer token NOT required) -------
      # The worker's secret_hash is itself the HMAC key. See
      # src/cronlord/auth/worker_auth.cr for the full contract.

      post "/api/workers/lease" do |env|
        body = env.request.body.try(&.gets_to_end) || ""
        worker = authenticate_worker(env, body)
        next unless worker
        payload = parse_body_raw(body)
        lease_sec = payload.try(&.["lease_sec"]?).try(&.as_i?) || 60
        run = dispatch_lease(worker, lease_sec)
        env.response.content_type = "application/json"
        if run.nil?
          env.response.status_code = 204
          next
        end
        job = Job.find(run.job_id)
        {
          "run_id"           => run.id,
          "job"              => job,
          "lease_expires_at" => run.lease_expires_at,
          "heartbeat_every"  => lease_sec // 2,
        }.to_json
      end

      post "/api/workers/heartbeat" do |env|
        body = env.request.body.try(&.gets_to_end) || ""
        worker = authenticate_worker(env, body)
        next unless worker
        payload = parse_body_raw(body)
        run_id = payload.try(&.["run_id"]?).try(&.as_s?)
        lease_sec = payload.try(&.["lease_sec"]?).try(&.as_i?) || 60
        unless run_id
          env.response.status_code = 400
          next({"error" => "run_id required"}.to_json)
        end
        run = Run.find(run_id)
        if run.nil? || run.worker_id != worker.id
          env.response.status_code = 404
          next({"error" => "run not leased by this worker"}.to_json)
        end
        if run.status == "cancelling"
          env.response.status_code = 410
          env.response.content_type = "application/json"
          next({"cancelled" => true}.to_json)
        end
        run.heartbeat!(lease_sec)
        env.response.content_type = "application/json"
        {"lease_expires_at" => run.lease_expires_at}.to_json
      end

      post "/api/workers/finish" do |env|
        body = env.request.body.try(&.gets_to_end) || ""
        worker = authenticate_worker(env, body)
        next unless worker
        payload = parse_body_raw(body)
        run_id = payload.try(&.["run_id"]?).try(&.as_s?)
        status = payload.try(&.["status"]?).try(&.as_s?) || "fail"
        exit_code = payload.try(&.["exit_code"]?).try(&.as_i?)
        error = payload.try(&.["error"]?).try(&.as_s?)
        log_blob = payload.try(&.["log"]?).try(&.as_s?)
        unless run_id
          env.response.status_code = 400
          next({"error" => "run_id required"}.to_json)
        end
        run = Run.find(run_id)
        if run.nil? || run.worker_id != worker.id
          env.response.status_code = 404
          next({"error" => "run not leased by this worker"}.to_json)
        end
        if log_blob && !log_blob.empty?
          begin
            Dir.mkdir_p(File.dirname(run.log_path))
            File.write(run.log_path, log_blob)
          rescue ex
            STDERR.puts "[workers/finish] log write failed: #{ex.message}"
          end
        end
        run.finish_from_worker!(status, exit_code, error)
        job = Job.find(run.job_id)
        Notifier.deliver(job, run) if job
        Audit.write("run.finish", actor: "worker:#{worker.id}", target: "run:#{run.id}",
          meta: {"status" => JSON::Any.new(status)})
        env.response.content_type = "application/json"
        {"ok" => true}.to_json
      end

      post "/api/github/sync" do |env|
        next unless require_token(env, cfg)
        unless cfg.github.configured?
          env.response.status_code = 422
          env.response.content_type = "application/json"
          next({"error" => "github not configured"}.to_json)
        end
        result = GithubSync.sync(cfg)
        sched.kick if result.total > 0
        env.response.content_type = "application/json"
        env.response.status_code = result.ok? ? 200 : 207
        result.to_json
      end

      # Cron explain - powers the live preview in the job editor.
      get "/api/cron/explain" do |env|
        env.response.content_type = "application/json"
        expr = env.params.query["expr"]? || ""
        tz_name = env.params.query["tz"]?.presence || "UTC"
        begin
          location = Time::Location.load(tz_name)
          cron = Cron.parse(expr)
          fires = cron.next_n(3, Time.utc, location)
          abbr = tz_name == "UTC" ? "UTC" : tz_name
          formatter = ->(t : Time) { "#{t.in(location).to_s("%Y-%m-%d %H:%M")} #{abbr}" }
          {
            "ok"       => true,
            "describe" => cron.describe,
            "tz"       => tz_name,
            "next"     => fires.first?.try { |t| formatter.call(t) } || "-",
            "fires"    => fires.map { |t| formatter.call(t) },
          }.to_json
        rescue ex : Cron::ParseError
          env.response.status_code = 400
          {"ok" => false, "error" => ex.message}.to_json
        rescue Time::Location::InvalidLocationNameError
          env.response.status_code = 400
          {"ok" => false, "error" => "unknown timezone: #{tz_name}"}.to_json
        end
      end

      # ---- GitHub webhook trigger -----------------------------------------
      # Verifies X-Hub-Signature-256, then fires any enabled job whose
      # category == "github:<event>" or whose labels include "github:<repo>".
      # HMAC check is intentionally first — no DB work on unauthenticated calls.
      post "/webhooks/github" do |env|
        secret = cfg.github_webhook_secret
        unless secret
          env.response.status_code = 503
          env.response.content_type = "application/json"
          next({"error" => "webhook secret not configured"}.to_json)
        end

        body = env.request.body.try(&.gets_to_end) || ""

        sig_header = env.request.headers["X-Hub-Signature-256"]?
        unless sig_header
          env.response.status_code = 400
          env.response.content_type = "application/json"
          next({"error" => "missing X-Hub-Signature-256"}.to_json)
        end

        expected = "sha256=" + OpenSSL::HMAC.hexdigest(:sha256, secret, body)
        unless Auth::Hmac.secure_compare(expected, sig_header)
          env.response.status_code = 401
          env.response.content_type = "application/json"
          next({"error" => "signature mismatch"}.to_json)
        end

        event = env.request.headers["X-GitHub-Event"]? || "push"

        payload = begin
          JSON.parse(body)
        rescue JSON::ParseException
          env.response.status_code = 400
          env.response.content_type = "application/json"
          next({"error" => "invalid JSON body"}.to_json)
        end

        repo = payload["repository"]?.try(&.["full_name"]?).try(&.as_s?) || ""

        category_tag = "github:#{event}"
        repo_label = "github:#{repo}"

        matched = Job.all.select do |job|
          next false unless job.enabled
          job.category == category_tag || job.labels.includes?(repo_label)
        end

        triggered_ids = matched.map do |job|
          run = sched.trigger_now(job, trigger: "webhook:github")
          Audit.write("job.run", actor: "webhook:github", target: "job:#{job.id}",
            meta: {
              "run_id" => JSON::Any.new(run.id),
              "event"  => JSON::Any.new(event),
              "repo"   => JSON::Any.new(repo),
            })
          job.id
        end

        env.response.content_type = "application/json"
        {"triggered" => triggered_ids.size, "jobs" => triggered_ids}.to_json
      end
    end

    # --------------------------------------------------------------- HTML ---

    private def install_html_routes
      cfg = @config
      sched = @scheduler
      server = self

      # ---- GitHub OAuth routes (exempt from session guard) ----------------

      get "/auth/github" do |env|
        next env.redirect("/") unless cfg.oauth_configured?
        state = Auth.random_state
        env.response.headers["Set-Cookie"] =
          "#{Auth::STATE_COOKIE}=#{state}; HttpOnly; SameSite=Lax; Max-Age=600; Path=/"
        redirect_uri = "#{worker_base_url(env)}/auth/github/callback"
        env.redirect Auth.authorize_url(cfg.github_client_id.not_nil!, redirect_uri, state)
      end

      get "/auth/github/callback" do |env|
        unless cfg.oauth_configured?
          env.response.status_code = 503
          next "OAuth not configured."
        end
        code = env.params.query["code"]?
        state = env.params.query["state"]?
        stored_state = env.request.headers["Cookie"]?
          .to_s.split(";").map(&.strip)
          .find(&.starts_with?("#{Auth::STATE_COOKIE}="))
          .try { |pair| pair.split("=", 2)[1]? }
        unless code && state && stored_state && state == stored_state
          env.response.status_code = 400
          next "OAuth state mismatch — go back and try again."
        end
        redirect_uri = "#{worker_base_url(env)}/auth/github/callback"
        token = Auth.exchange_code(
          cfg.github_client_id.not_nil!,
          cfg.github_client_secret.not_nil!,
          code,
          redirect_uri
        )
        unless token
          env.response.status_code = 502
          next "GitHub token exchange failed."
        end
        user = Auth.fetch_user(token)
        unless user
          env.response.status_code = 502
          next "Could not fetch GitHub user."
        end
        session_val = Auth.encode_session(user, cfg.session_secret.not_nil!)
        env.response.headers["Set-Cookie"] =
          "#{Auth::SESSION_COOKIE}=#{session_val}; HttpOnly; SameSite=Lax; Max-Age=#{Auth::SESSION_TTL}; Path=/"
        env.redirect "/"
      end

      get "/auth/logout" do |env|
        env.response.headers["Set-Cookie"] =
          "#{Auth::SESSION_COOKIE}=; HttpOnly; SameSite=Lax; Max-Age=0; Path=/"
        env.redirect "/auth/github"
      end

      # Set the _cronlord_token cookie from ?token= so the UI stops demanding
      # it on every form POST. Only used when GitHub OAuth is not configured;
      # OAuth sessions take precedence everywhere. The redirect strips ?token=
      # out of the URL so the browser history doesn't keep it.
      get "/auth/token" do |env|
        presented = env.params.query["token"]?
        expected = cfg.admin_token
        return_to = env.params.query["return"]? || "/"
        return_to = "/" unless return_to.starts_with?("/") && !return_to.starts_with?("//")
        unless expected && presented && Auth::Hmac.secure_compare(expected, presented)
          env.response.status_code = 401
          env.response.content_type = "text/plain"
          next "Bad token."
        end
        max_age = 60 * 60 * 24 * 7 # one week
        env.response.headers["Set-Cookie"] =
          "_cronlord_token=#{presented}; HttpOnly; SameSite=Lax; Max-Age=#{max_age}; Path=/"
        env.redirect return_to
      end

      # Clear the token cookie, local equivalent of /auth/logout for token auth.
      get "/auth/token/forget" do |env|
        env.response.headers["Set-Cookie"] =
          "_cronlord_token=; HttpOnly; SameSite=Lax; Max-Age=0; Path=/"
        env.redirect "/"
      end

      # ---- Session resolver -----------------------------------------------
      # Returns the verified session or nil. Defined once, closed over cfg.
      # Every guarded route calls this and redirects to /auth/github on nil.

      resolve_session = ->(env : HTTP::Server::Context) {
        secret = cfg.session_secret
        return nil unless secret
        cookie_header = env.request.headers["Cookie"]?
        return nil unless cookie_header
        val = cookie_header.split(";").map(&.strip)
          .find(&.starts_with?("#{Auth::SESSION_COOKIE}="))
          .try { |pair| pair.split("=", 2)[1]? }
        return nil unless val
        Auth.decode_session(val, secret)
      }

      get "/" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Overview"
        nav_active = "overview"
        show_new_job = true
        theme = "light"

        jobs = Job.all
        enabled_count = jobs.count(&.enabled)
        all_runs = Run.recent(limit: 300)
        running_count = all_runs.count { |r| r.status == "running" }
        cutoff = (Time.utc - 24.hours).to_unix
        last_day = all_runs.select { |r| (r.started_at || 0) >= cutoff }
        runs_24h = last_day.size
        fails = last_day.count { |r| ["fail", "timeout"].includes?(r.status) }
        fail_rate = last_day.empty? ? "0%" : "#{(100.0 * fails / last_day.size).round(1)}%"

        next_fires = [] of Tuple(Time, Job)
        now = Time.utc
        jobs.select(&.enabled).each do |j|
          begin
            t = Cron.parse(j.schedule).next_after(now, j.location)
            next_fires << {t, j} if t
          rescue Cron::ParseError
          rescue ArgumentError
          end
        end
        next_fires = next_fires.sort_by(&.[0]).first(8)

        job_by_id = jobs.each_with_object({} of String => Job) { |j, h| h[j.id] = j }
        recent_runs = all_runs.first(10).map { |r|
          name = job_by_id[r.job_id]?.try(&.name) || r.job_id
          {r, name}
        }

        status_class = ->(s : String) { ViewHelpers.status_class(s) }

        render "src/cronlord/views/overview.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/jobs" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Jobs"
        nav_active = "jobs"
        show_new_job = true
        theme = "light"

        now = Time.utc
        raw = Job.all.sort_by { |j| {j.enabled ? 0 : 1, j.name.downcase} }
        jobs = raw.map do |j|
          nxt = begin
            Cron.parse(j.schedule).next_after(now, j.location)
          rescue Cron::ParseError
            nil
          rescue ArgumentError
            nil
          end
          {j, nxt}
        end

        render "src/cronlord/views/jobs_index.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/jobs/new" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "New job"
        nav_active = "jobs"
        show_new_job = false
        theme = "light"
        is_new = true
        job = Job.new(Job.new_id, "", "shell", "*/5 * * * *", "echo hello")
        form_action = "/jobs"
        schedule_description = Cron.parse(job.schedule).describe
        schedule_next = format_next_local(job)
        recent_runs = [] of Run
        status_class = ->(s : String) { ViewHelpers.status_class(s) }
        webhook_url = job.args["webhook_url"]?.try(&.as_s?) || ""
        slack_webhook_url = job.args["slack_webhook_url"]?.try(&.as_s?) || ""
        render "src/cronlord/views/job_edit.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/jobs/:id" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        job = Job.find(env.params.url["id"])
        if job.nil?
          env.response.status_code = 404
          next "Not found"
        end
        page_title = job.name
        nav_active = "jobs"
        show_new_job = false
        theme = "light"
        is_new = false
        form_action = "/jobs/#{job.id}"
        schedule_description = (Cron.parse(job.schedule).describe rescue job.schedule)
        schedule_next = format_next_local(job)
        recent_runs = Run.recent(job_id: job.id, limit: 15)
        status_class = ->(s : String) { ViewHelpers.status_class(s) }
        webhook_url = job.args["webhook_url"]?.try(&.as_s?) || ""
        slack_webhook_url = job.args["slack_webhook_url"]?.try(&.as_s?) || ""
        render "src/cronlord/views/job_edit.ecr", "src/cronlord/views/layout.ecr"
      end

      post "/jobs" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        form = env.params.body
        begin
          job = job_from_form(form)
        rescue ex : InvalidJobIdError
          env.response.status_code = 400
          next "invalid job id (must match /A-Za-z0-9_][A-Za-z0-9_.-]*/, no '..')"
        end
        job.upsert
        Audit.write("job.create", actor: "ui", target: "job:#{job.id}",
          meta: {"name" => JSON::Any.new(job.name), "kind" => JSON::Any.new(job.kind)})
        sched.kick
        env.redirect "/jobs/#{job.id}"
      end

      post "/jobs/:id" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        existing = Job.find(env.params.url["id"])
        unless existing
          env.response.status_code = 404
          next "Not found"
        end
        form = env.params.body
        begin
          job = job_from_form(form, base: existing)
        rescue ex : InvalidJobIdError
          env.response.status_code = 400
          next "invalid job id (must match /A-Za-z0-9_][A-Za-z0-9_.-]*/, no '..')"
        end
        job.upsert
        Audit.write("job.update", actor: "ui", target: "job:#{job.id}",
          meta: {"name" => JSON::Any.new(job.name), "kind" => JSON::Any.new(job.kind)})
        sched.kick
        env.redirect "/jobs/#{job.id}"
      end

      post "/jobs/:id/run" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        job = Job.find(env.params.url["id"])
        if job.nil?
          env.response.status_code = 404
          next "Not found"
        end
        run = sched.trigger_now(job, trigger: "ui")
        Audit.write("job.run", actor: "ui", target: "job:#{job.id}",
          meta: {"run_id" => JSON::Any.new(run.id)})
        env.redirect "/runs/#{run.id}"
      end

      post "/jobs/:id/delete" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        id = env.params.url["id"]
        if Job.delete(id)
          Audit.write("job.delete", actor: "ui", target: "job:#{id}")
          sched.kick
        end
        env.redirect "/jobs"
      end

      get "/runs" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Runs"
        nav_active = "runs"
        show_new_job = false
        theme = "light"

        status_filter = env.params.query["status"]?.presence
        job_filter = env.params.query["job_id"]?.presence
        runs = Run.recent(job_id: job_filter, limit: 200)
        runs = runs.select { |r| r.status == status_filter } if status_filter

        jobs = Job.all.sort_by(&.name.downcase)
        job_names = jobs.each_with_object({} of String => String) { |j, h| h[j.id] = j.name }

        status_class = ->(s : String) { ViewHelpers.status_class(s) }
        duration_for = ->(r : Run) { ViewHelpers.duration_for(r) }

        render "src/cronlord/views/runs_index.ecr", "src/cronlord/views/layout.ecr"
      end

      post "/runs/:id/cancel" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        run = find_run(env.params.url["id"])
        if run.nil?
          env.response.status_code = 404
          next "Not found"
        end
        apply_cancel(run)
        env.response.headers["Location"] = "/runs/#{run.id}"
        env.response.status_code = 303
        ""
      end

      get "/runs/:id" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        run = find_run(env.params.url["id"])
        if run.nil?
          env.response.status_code = 404
          next "Not found"
        end
        job = Job.find(run.job_id)
        job_name = job.try(&.name) || run.job_id
        page_title = "Run | #{job_name}"
        nav_active = "runs"
        show_new_job = false
        theme = "light"
        duration = ViewHelpers.duration_for(run)
        status_class = ->(s : String) { ViewHelpers.status_class(s) }
        initial_log = File.exists?(run.log_path) ? File.read(run.log_path) : ""
        render "src/cronlord/views/run_show.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/audit" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Audit"
        nav_active = "audit"
        show_new_job = false
        theme = "light"
        entries = Audit.recent(limit: 500)
        action_class = ->(action : String) { ViewHelpers.action_class(action) }
        meta_summary = ->(entry : Audit) { ViewHelpers.meta_summary(entry) }
        render "src/cronlord/views/audit.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/doctor" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Doctor"
        nav_active = "doctor"
        show_new_job = false
        theme = "light"
        checks = Doctor.collect_public(config)
        render "src/cronlord/views/doctor.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/api/doctor" do |env|
        env.response.content_type = "application/json"
        checks = Doctor.collect_public(config)
        rows = checks.map do |c|
          {"name" => c.name, "status" => c.status.to_s.downcase, "detail" => c.detail}
        end
        {"version" => CronLord::VERSION, "checks" => rows}.to_json
      end

      get "/settings" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Settings"
        nav_active = "settings"
        show_new_job = false
        theme = "light"
        render "src/cronlord/views/settings.ecr", "src/cronlord/views/layout.ecr"
      end

      # ---- GitHub sync UI ------------------------------------------------

      get "/github" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "GitHub Sync"
        nav_active = "github"
        show_new_job = false
        theme = "light"
        github_jobs = Job.all.select { |j| j.source == "github" }
        last_sync = nil.as(GithubSync::Result?)
        render "src/cronlord/views/github.ecr", "src/cronlord/views/layout.ecr"
      end

      post "/github/sync" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        unless cfg.github.configured?
          env.response.headers["Location"] = "/github"
          env.response.status_code = 303
          next
        end
        result = GithubSync.sync(cfg)
        sched.kick if result.total > 0
        Audit.write("github.sync", actor: "ui",
          meta: {
            "imported" => JSON::Any.new(result.imported.to_i64),
            "updated"  => JSON::Any.new(result.updated.to_i64),
            "errors"   => JSON::Any.new(result.errors.size.to_i64),
          })
        last_sync = result
        page_title = "GitHub Sync"
        nav_active = "github"
        show_new_job = false
        theme = "light"
        github_jobs = Job.all.select { |j| j.source == "github" }
        render "src/cronlord/views/github.ecr", "src/cronlord/views/layout.ecr"
      end

      # ---- Workers UI ----------------------------------------------------

      get "/workers" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Workers"
        nav_active = "workers"
        show_new_job = false
        theme = "light"
        workers = Worker.all
        render "src/cronlord/views/workers_index.ecr", "src/cronlord/views/layout.ecr"
      end

      get "/workers/new" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Register worker"
        nav_active = "workers"
        show_new_job = false
        theme = "light"
        render "src/cronlord/views/worker_new.ecr", "src/cronlord/views/layout.ecr"
      end

      post "/workers" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        current_user = nil.as(Auth::Session?)
        name = env.params.body["name"]?.to_s.strip
        if name.empty?
          env.response.status_code = 400
          env.response.print "name is required"
          next
        end
        labels = split_labels(env.params.body["labels"]?.to_s)
        worker, plaintext_secret = Worker.register(name, labels)
        Audit.write("worker.create", actor: "ui", target: "worker:#{worker.id}",
          meta: {"name" => JSON::Any.new(name)})

        hmac_key = Worker.hash_secret(plaintext_secret)
        base_url = worker_base_url(env)
        page_title = "Worker registered"
        nav_active = "workers"
        show_new_job = false
        theme = "light"
        render "src/cronlord/views/worker_created.ecr", "src/cronlord/views/layout.ecr"
      end

      post "/workers/:id/enable" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        worker = Worker.find(env.params.url["id"])
        if worker
          worker.enabled = true
          worker.upsert
          Audit.write("worker.update", actor: "ui", target: "worker:#{worker.id}",
            meta: {"enabled" => JSON::Any.new(true)})
        end
        env.redirect "/workers"
      end

      post "/workers/:id/disable" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        worker = Worker.find(env.params.url["id"])
        if worker
          worker.enabled = false
          worker.upsert
          Audit.write("worker.update", actor: "ui", target: "worker:#{worker.id}",
            meta: {"enabled" => JSON::Any.new(false)})
        end
        env.redirect "/workers"
      end

      post "/workers/:id/delete" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        id = env.params.url["id"]
        if Worker.delete(id)
          Audit.write("worker.delete", actor: "ui", target: "worker:#{id}", meta: {} of String => JSON::Any)
        end
        env.redirect "/workers"
      end

      # ---- Grimoire ----------------------------------------------------------

      get "/grimoire" do |env|
        if cfg.oauth_configured?
          current_user = resolve_session.call(env)
          next env.redirect("/auth/github") unless current_user
        else
          current_user = nil.as(Auth::Session?)
        end
        page_title = "Grimoire"
        nav_active = "grimoire"
        show_new_job = false
        theme = "light"

        gp = cfg.grimoire_path
        grimoire_present = GrimoireLoader.present?(gp)
        rituals_by_cat = grimoire_present && gp ? GrimoireLoader.load(gp) : {} of String => Array(GrimoireLoader::Ritual)
        installed_ids = Job.all.map(&.id).to_set

        render "src/cronlord/views/grimoire.ecr", "src/cronlord/views/layout.ecr"
      end

      # Install a single ritual by its relative file path within the grimoire.
      # Returns JSON so the page JS can update the button state without a reload.
      post "/grimoire/install" do |env|
        next unless server.require_write_auth(env, cfg, resolve_session)
        env.response.content_type = "application/json"

        gp = cfg.grimoire_path
        unless gp && GrimoireLoader.present?(gp)
          env.response.status_code = 503
          next({"error" => "grimoire not found"}.to_json)
        end

        rel_path = env.params.body["path"]?.to_s.strip
        if rel_path.empty?
          env.response.status_code = 400
          next({"error" => "path required"}.to_json)
        end

        ritual = GrimoireLoader.load_one(gp, rel_path)
        unless ritual
          env.response.status_code = 404
          next({"error" => "ritual not found or invalid path"}.to_json)
        end

        h = {
          "id"          => JSON::Any.new(ritual.id),
          "name"        => JSON::Any.new(ritual.name),
          "description" => JSON::Any.new(ritual.description),
          "category"    => JSON::Any.new(ritual.category),
          "schedule"    => JSON::Any.new(ritual.schedule),
          "command"     => JSON::Any.new(ritual.command),
          "kind"        => JSON::Any.new(ritual.kind),
          "enabled"     => JSON::Any.new(ritual.enabled),
          "timezone"    => JSON::Any.new(ritual.timezone),
          "timeout_sec" => JSON::Any.new(ritual.timeout_sec.to_i64),
          "source"      => JSON::Any.new("grimoire"),
        }
        job = build_job(h)
        unless job
          env.response.status_code = 422
          next({"error" => "could not build job from ritual"}.to_json)
        end

        existed = !Job.find(job.id).nil?
        job.upsert
        Audit.write(existed ? "job.update" : "job.create", actor: "grimoire",
          target: "job:#{job.id}",
          meta: {
            "name"   => JSON::Any.new(job.name),
            "ritual" => JSON::Any.new(rel_path),
          })
        sched.kick

        env.response.status_code = existed ? 200 : 201
        {"ok" => true, "id" => job.id, "existed" => existed}.to_json
      end
    end

    # ------------------------------------------------------------ helpers ---

    private def stream_log(env, run : Run)
      env.response.content_type = "text/event-stream"
      env.response.headers["Cache-Control"] = "no-cache"
      env.response.headers["X-Accel-Buffering"] = "no"
      io = env.response
      if File.exists?(run.log_path)
        File.open(run.log_path, "r") do |f|
          f.each_line { |line| io.puts "data: #{line}"; io.puts }
          io.flush
        end
      end
      io.puts "event: end"
      io.puts "data: #{run.status}"
      io.puts
      io.flush
    end

    # Fallback for layout.ecr when a route block renders it without defining
    # a `current_user` local. Route blocks that know the real session still
    # shadow this with their own local via `current_user = resolve_session.call(env)`.
    private def current_user : Auth::Session?
      nil
    end

    private def require_token(env, cfg : Config) : Bool
      expected = cfg.admin_token
      if expected.nil?
        # No token configured — refuse all API writes. Read-only routes
        # (healthz, version, metrics) skip this check so they still work.
        env.response.status_code = 403
        env.response.content_type = "application/json"
        env.response.print({"error" => "admin_token not configured — set CRONLORD_ADMIN_TOKEN"}.to_json)
        return false
      end
      presented = env.request.headers["Authorization"]?.try(&.sub(/^Bearer\s+/i, ""))
      presented ||= env.params.query["token"]?
      if Auth::Hmac.secure_compare(expected, presented)
        true
      else
        env.response.status_code = 401
        env.response.content_type = "application/json"
        env.response.print({"error" => "unauthorized"}.to_json)
        false
      end
    end

    # Guard for HTML write routes. Requires EITHER a valid OAuth session
    # OR the admin_token as a query param / cookie. Returns true if authorized.
    # Protected so Kemal route closures can call it via `server.require_write_auth`.
    protected def require_write_auth(env, cfg : Config, resolve_session : Proc(HTTP::Server::Context, Auth::Session?)) : Bool
      # OAuth session wins if configured
      if cfg.oauth_configured?
        session = resolve_session.call(env)
        return true if session
        env.redirect("/auth/github")
        return false
      end
      # Fall back to admin_token check via cookie or query param
      expected = cfg.admin_token
      unless expected
        env.response.status_code = 403
        env.response.content_type = "text/plain"
        env.response.print "No auth configured. Set CRONLORD_ADMIN_TOKEN or configure GitHub OAuth."
        return false
      end
      # Check token from _cronlord_token cookie or ?token= query. On a valid
      # ?token= query we also set the cookie so follow-up form POSTs don't have
      # to carry the token themselves.
      cookie_token = env.request.headers["Cookie"]?
        .to_s.split(";").map(&.strip)
        .find(&.starts_with?("_cronlord_token="))
        .try { |pair| pair.split("=", 2)[1]? }
      query_token = env.params.query["token"]?
      presented = cookie_token || query_token
      if presented && Auth::Hmac.secure_compare(expected, presented)
        if cookie_token.nil? && query_token
          max_age = 60 * 60 * 24 * 7
          env.response.headers["Set-Cookie"] =
            "_cronlord_token=#{query_token}; HttpOnly; SameSite=Lax; Max-Age=#{max_age}; Path=/"
        end
        true
      else
        env.response.status_code = 401
        env.response.content_type = "text/plain"
        env.response.print "Unauthorized. Visit /auth/token?token=<admin_token> once, or pass ?token=<admin_token> on this request."
        false
      end
    end

    private def parse_body(env) : Hash(String, JSON::Any)?
      body = env.request.body.try(&.gets_to_end) || ""
      JSON.parse(body).as_h
    rescue
      env.response.status_code = 400
      env.response.content_type = "application/json"
      env.response.print({"error" => "invalid JSON"}.to_json)
      nil
    end

    private def build_job(h : Hash(String, JSON::Any)) : Job?
      id = h["id"]?.try(&.as_s?) || Job.new_id
      name = h["name"]?.try(&.as_s?) || id
      schedule = h["schedule"]?.try(&.as_s?)
      command = h["command"]?.try(&.as_s?)
      return nil unless schedule && command
      # MED #1: refuse a job id that could escape log_dir or audit target
      # (defense-in-depth; scheduler.run_log_path re-validates on write).
      return nil unless Server.valid_job_id?(id)
      kind = h["kind"]?.try(&.as_s?) || "shell"
      job = Job.new(id, name, kind, schedule, command)
      job.description = h["description"]?.try(&.as_s?) || ""
      job.category = h["category"]?.try(&.as_s?) || "default"
      job.timezone = h["timezone"]?.try(&.as_s?) || "UTC"
      job.timeout_sec = h["timeout_sec"]?.try(&.as_i?) || 0
      job.max_concurrent = h["max_concurrent"]?.try(&.as_i?) || 1
      enabled_any = h["enabled"]?
      job.enabled = enabled_any.nil? || (enabled_any.as_bool? != false)
      if env_any = h["env"]?
        env_any.as_h.each { |k, v| job.env[k] = v.as_s? || v.to_s }
      end
      job.source = h["source"]?.try(&.as_s?) || "api"
      job.executor = h["executor"]?.try(&.as_s?) || "local"
      if labels_any = h["labels"]?
        job.labels = labels_any.as_a.compact_map(&.as_s?)
      end
      job.retry_count = h["retry_count"]?.try(&.as_i?) || 0
      job.retry_delay_sec = h["retry_delay_sec"]?.try(&.as_i?) || 30
      if rb = h["retry_backoff"]?.try(&.as_s?)
        job.retry_backoff = (rb == "linear" || rb == "exponential") ? rb : "exponential"
      end
      job.working_dir = h["working_dir"]?.try(&.as_s?)
      # args passthrough first so top-level explicit fields below win
      # over any nested args.webhook_url / args.slack_webhook_url.
      if args_hash = h["args"]?.try(&.as_h?)
        args_hash.each { |k, v| job.args[k] = v }
      end
      if webhook = h["webhook_url"]?.try(&.as_s?)
        job.args["webhook_url"] = JSON::Any.new(webhook) unless webhook.empty?
      end
      if slack = h["slack_webhook_url"]?.try(&.as_s?)
        job.args["slack_webhook_url"] = JSON::Any.new(slack) unless slack.empty?
      end
      job
    end

    class InvalidJobIdError < Exception; end

    private def job_from_form(form : HTTP::Params, base : Job? = nil) : Job
      id = form["id"]?.presence || base.try(&.id) || Job.new_id
      # MED #1: identical charset as the API path — reject traversal /
      # separator characters before the id becomes a log-path segment.
      raise InvalidJobIdError.new(id) unless Server.valid_job_id?(id)
      name = form["name"]?.presence || id
      kind = form["kind"]?.presence || "shell"
      schedule = form["schedule"]?.presence || "*/5 * * * *"
      command = form["command"]?.presence || ""
      job = base || Job.new(id, name, kind, schedule, command)
      job.id = id if base.nil?
      job.name = name
      job.kind = kind
      job.schedule = schedule
      job.command = command
      job.description = form["description"]? || ""
      job.category = form["category"]?.presence || "default"
      job.timezone = form["timezone"]?.presence || "UTC"
      job.timeout_sec = form["timeout_sec"]?.try(&.to_i32?) || 0
      job.max_concurrent = form["max_concurrent"]?.try(&.to_i32?) || 1
      job.retry_count = form["retry_count"]?.try(&.to_i32?) || 0
      if rb = form["retry_backoff"]?.presence
        job.retry_backoff = (rb == "linear" || rb == "exponential") ? rb : "exponential"
      end
      job.enabled = form["enabled"]? != "0"
      job.executor = (form["executor"]?.presence == "worker") ? "worker" : "local"
      labels_raw = form["labels"]? || ""
      job.labels = labels_raw.split(',').map(&.strip).reject(&.empty?)
      job.source = base.try(&.source) || "api"
      webhook = form["webhook_url"]?.try(&.strip)
      if webhook && !webhook.empty?
        job.args["webhook_url"] = JSON::Any.new(webhook)
      else
        job.args.delete("webhook_url")
      end
      slack = form["slack_webhook_url"]?.try(&.strip)
      if slack && !slack.empty?
        job.args["slack_webhook_url"] = JSON::Any.new(slack)
      else
        job.args.delete("slack_webhook_url")
      end
      job.working_dir = form["working_dir"]?.presence
      job
    end

    private def split_labels(raw : String) : Array(String)
      raw.split(',').map(&.strip).reject(&.empty?)
    end

    private def format_next_local(job : Job) : String
      loc = job.location
      t = Cron.parse(job.schedule).next_after(Time.utc, loc)
      return "-" unless t
      abbr = job.timezone == "UTC" ? "UTC" : job.timezone
      "#{t.in(loc).to_s("%F %H:%M")} #{abbr}"
    rescue
      "-"
    end

    private def worker_base_url(env) : String
      scheme = env.request.headers["X-Forwarded-Proto"]? || "http"
      host = env.request.headers["Host"]? || "localhost:7070"
      "#{scheme}://#{host}"
    end

    private def find_run(id : String) : Run?
      Run.find(id) || Run.recent(limit: 2000).find { |r| r.id == id }
    end

    private def authenticate_worker(env, body : String) : Worker?
      Auth::WorkerAuth.authenticate(env, body)
    rescue ex : Auth::WorkerAuth::AuthError
      env.response.status_code = 401
      env.response.content_type = "application/json"
      env.response.print({"error" => ex.message}.to_json)
      nil
    end

    private def parse_body_raw(body : String) : Hash(String, JSON::Any)?
      return nil if body.empty?
      JSON.parse(body).as_h
    rescue
      nil
    end

    # Pick the oldest queued run for a job this worker is eligible to
    # execute. Eligibility: job.executor == "worker", enabled, and at least
    # one matching label (or the job has no label requirements).
    private def dispatch_lease(worker : Worker, lease_sec : Int32) : Run?
      worker_labels = worker.labels
      eligible_ids = Job.all.compact_map do |job|
        next nil unless job.executor == "worker"
        next nil unless job.enabled
        next nil unless label_match?(job.labels, worker_labels)
        job.id
      end
      return nil if eligible_ids.empty?
      Run.try_lease!(worker.id, lease_sec, eligible_ids)
    end

    private def label_match?(required : Array(String), available : Array(String)) : Bool
      return true if required.empty?
      required.any? { |l| available.includes?(l) }
    end

    # Work out what cancelling `run` means from its current state and do it.
    # Returns `{status_code, body}` for the caller to serialize.
    private def apply_cancel(run : Run) : Tuple(Int32, Hash(String, JSON::Any))
      case run.status
      when "queued"
        if Run.cancel_queued!(run.id)
          Audit.write("run.cancel", actor: "api", target: "run:#{run.id}",
            meta: {"from" => JSON::Any.new("queued")})
          {200, {"status" => JSON::Any.new("cancelled"), "phase" => JSON::Any.new("queued")}}
        else
          # Lost the race - somebody moved it between find and update.
          {409, {"error" => JSON::Any.new("state_changed")}}
        end
      when "running"
        # Flip to `cancelling`. Local shell runners see the signal via
        # CancelRegistry; worker-leased runs get a 410 on next heartbeat.
        if Run.mark_cancelling!(run.id)
          delivered = Runner::CancelRegistry.signal(run.id)
          Audit.write("run.cancel", actor: "api", target: "run:#{run.id}",
            meta: {"from"  => JSON::Any.new("running"),
                   "local" => JSON::Any.new(delivered)})
          {202, {
            "status" => JSON::Any.new("cancelling"),
            "phase"  => JSON::Any.new(delivered ? "local_signalled" : "awaiting_worker"),
          }}
        else
          {409, {"error" => JSON::Any.new("state_changed")}}
        end
      when "cancelling"
        {202, {"status" => JSON::Any.new("cancelling"), "phase" => JSON::Any.new("already_pending")}}
      else
        {409, {"error"  => JSON::Any.new("terminal"),
               "status" => JSON::Any.new(run.status)}}
      end
    end
  end
end
