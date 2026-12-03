require "json"
require "toml"

module CronLord
  # Runtime configuration loaded from cronlord.toml + environment overrides.
  struct Config
    getter listen_host : String
    getter listen_port : Int32
    getter data_dir : String
    getter db_path : String
    getter log_dir : String
    getter admin_token : String?
    getter github_webhook_secret : String?
    getter file_jobs : Array(FileJob)
    getter github : GithubConfig
    getter session_secret : String?
    getter github_client_id : String?
    getter github_client_secret : String?
    getter grimoire_path : String?
    getter allowed_permission_modes : Array(String)
    getter force_loopback : Bool
    getter allow_private_http_targets : Bool
    getter dead_letter_threshold : Int32
    getter llm_engines : Hash(String, LLMEngine)

    DEFAULT_PATH = "cronlord.toml"

    # Safe default: only these Claude permission modes are allowed in jobs.
    # "dangerously-skip-permissions" must be explicitly added to the allowlist.
    SAFE_PERMISSION_MODES = ["plan", "auto-accept-reads"]

    struct LLMEngine
      include ::JSON::Serializable
      property name : String
      property url : String      # OpenAI-compatible base URL (e.g. http://localhost:1234/v1)
      property model : String    # model ID to use
      property kind : String     # "ollama" | "lmstudio" | "openai-compat"
      property api_key : String? # optional API key

      def initialize(@name, @url, @model, @kind = "openai-compat", @api_key = nil)
      end
    end

    struct GithubConfig
      getter repo : String?
      getter branch : String
      getter path : String
      getter token : String?
      getter auto_sync : Bool

      def initialize(@repo = nil, @branch = "main", @path = "cronlord.toml",
                     @token = nil, @auto_sync = false)
      end

      def configured? : Bool
        !@repo.nil?
      end

      def raw_url : String?
        r = @repo
        return nil unless r
        "https://raw.githubusercontent.com/#{r}/#{@branch}/#{@path}"
      end
    end

    struct FileJob
      include ::JSON::Serializable
      property id : String
      property name : String
      property schedule : String
      property command : String
      property kind : String = "shell"
      property enabled : Bool = true
      property category : String = "default"
      property timeout_sec : Int32 = 0
      property max_concurrent : Int32 = 1
      property timezone : String = "UTC"

      def initialize(@id, @name, @schedule, @command, @kind = "shell",
                     @enabled = true, @category = "default",
                     @timeout_sec = 0, @max_concurrent = 1, @timezone = "UTC")
      end
    end

    def initialize(@listen_host, @listen_port, @data_dir, @db_path, @log_dir,
                   @admin_token, @github_webhook_secret, @file_jobs,
                   @github = GithubConfig.new,
                   @session_secret = nil.as(String?),
                   @github_client_id = nil.as(String?),
                   @github_client_secret = nil.as(String?),
                   @grimoire_path = nil.as(String?),
                   @allowed_permission_modes = SAFE_PERMISSION_MODES,
                   @force_loopback = false,
                   @allow_private_http_targets = false,
                   @dead_letter_threshold = 5,
                   @llm_engines = {} of String => LLMEngine)
    end

    def permission_mode_allowed?(mode : String) : Bool
      @allowed_permission_modes.includes?(mode)
    end

    def oauth_configured? : Bool
      !@github_client_id.nil? && !@github_client_secret.nil? && !@session_secret.nil?
    end

    def self.load(path : String = DEFAULT_PATH) : Config
      doc = if File.exists?(path)
              TOML.parse_file(path)
            else
              TOML::Table.new
            end

      server = doc["server"]?.try(&.as_h?) || TOML::Table.new
      storage = doc["storage"]?.try(&.as_h?) || TOML::Table.new

      # Precedence: env > toml > default.
      host = ENV["CRONLORD_HOST"]? || server["host"]?.try(&.as_s?) || "127.0.0.1"
      port = ENV["CRONLORD_PORT"]?.try(&.to_i32) || server["port"]?.try(&.as_i?) || 7070
      data_dir = ENV["CRONLORD_DATA"]? || storage["data_dir"]?.try(&.as_s?) || "var"
      db_path = ENV["CRONLORD_DB"]? || storage["db_path"]?.try(&.as_s?) || File.join(data_dir, "cronlord.db")
      log_dir = ENV["CRONLORD_LOG_DIR"]? || storage["log_dir"]?.try(&.as_s?) || File.join(data_dir, "logs")
      admin_token = ENV["CRONLORD_ADMIN_TOKEN"]? || server["admin_token"]?.try(&.as_s?)
      github_webhook_secret = ENV["CRONLORD_GITHUB_WEBHOOK_SECRET"]? ||
                              doc["github"]?.try(&.as_h?).try { |h| h["webhook_secret"]?.try(&.as_s?) }

      session_secret = ENV["CRONLORD_SESSION_SECRET"]? ||
                       server["session_secret"]?.try(&.as_s?)
      github_client_id = ENV["CRONLORD_GITHUB_CLIENT_ID"]? ||
                         doc["github"]?.try(&.as_h?).try { |h| h["client_id"]?.try(&.as_s?) }
      github_client_secret = ENV["CRONLORD_GITHUB_CLIENT_SECRET"]? ||
                             doc["github"]?.try(&.as_h?).try { |h| h["client_secret"]?.try(&.as_s?) }

      grimoire_section = doc["grimoire"]?.try(&.as_h?) || TOML::Table.new
      grimoire_path = ENV["CRONLORD_GRIMOIRE_PATH"]? ||
                      grimoire_section["path"]?.try(&.as_s?)
      # auto-detect adjacent grimoire directory if not explicitly set
      if grimoire_path.nil?
        candidates = [
          File.join(Dir.current, "..", "cronlord-grimoire"),
          File.join(Dir.current, "cronlord-grimoire"),
          File.expand_path("~/cronlord-grimoire"),
        ]
        grimoire_path = candidates.find { |p| Dir.exists?(File.join(p, "rituals")) }
      end

      # Security: permission mode allowlist for Claude runner
      security_section = doc["security"]?.try(&.as_h?) || TOML::Table.new
      allowed_modes_raw = ENV["CRONLORD_ALLOWED_PERMISSION_MODES"]?
      allowed_permission_modes = if allowed_modes_raw
                                   allowed_modes_raw.split(',').map(&.strip).reject(&.empty?)
                                 elsif modes_arr = security_section["allowed_permission_modes"]?.try(&.as_a?)
                                   modes_arr.compact_map(&.as_s?)
                                 else
                                   SAFE_PERMISSION_MODES
                                 end

      # Security: force loopback binding
      force_loopback = (ENV["CRONLORD_FORCE_LOOPBACK"]? == "1") ||
                       (security_section["force_loopback"]?.try(&.as_bool?) || false)

      # Security (SSRF): HTTP job + webhook outbound traffic blocks private,
      # loopback, link-local, CGNAT, 169.254.169.254, RFC1918 and
      # multicast/broadcast by default. Operators who legitimately hit
      # internal APIs opt in explicitly. ENV wins over TOML; setting the
      # TOML flag true flips the process-wide env for every call site
      # that reads HttpGuard.allow_private_default?.
      allow_private_http_targets = (security_section["allow_private_http_targets"]?.try(&.as_bool?) || false)
      if ENV["CRONLORD_ALLOW_PRIVATE_HTTP"]?.nil? && allow_private_http_targets
        ENV["CRONLORD_ALLOW_PRIVATE_HTTP"] = "1"
      end

      # Scheduler: dead-letter threshold. After this many consecutive
      # failures the job is auto-disabled and an audit entry is written.
      sched_section = doc["scheduler"]?.try(&.as_h?) || TOML::Table.new
      dead_letter_threshold = ENV["CRONLORD_DEAD_LETTER_THRESHOLD"]?.try(&.to_i32?) ||
                              sched_section["dead_letter_threshold"]?.try(&.as_i?) || 5

      # LLM engines: ollama, lmstudio, openai-compatible
      llm_engines = {} of String => LLMEngine
      if llm_section = doc["llm"]?.try(&.as_h?)
        llm_section.each do |engine_name, engine_val|
          next unless eh = engine_val.as_h?
          url = eh["url"]?.try(&.as_s?) || next
          model = eh["model"]?.try(&.as_s?) || next
          kind = eh["kind"]?.try(&.as_s?) || "openai-compat"
          api_key = eh["api_key"]?.try(&.as_s?)
          llm_engines[engine_name] = LLMEngine.new(
            name: engine_name, url: url, model: model, kind: kind, api_key: api_key
          )
        end
      end
      # Env-based quick engines: CRONLORD_LLM_OLLAMA_URL, CRONLORD_LLM_LMSTUDIO_URL
      if ollama_url = ENV["CRONLORD_LLM_OLLAMA_URL"]?
        llm_engines["ollama"] = LLMEngine.new(
          name: "ollama", url: ollama_url, model: ENV["CRONLORD_LLM_OLLAMA_MODEL"]? || "hermes3:70b", kind: "ollama"
        )
      end
      if lmstudio_url = ENV["CRONLORD_LLM_LMSTUDIO_URL"]?
        llm_engines["lmstudio"] = LLMEngine.new(
          name: "lmstudio", url: lmstudio_url, model: ENV["CRONLORD_LLM_LMSTUDIO_MODEL"]? || "", kind: "lmstudio"
        )
      end

      jobs = parse_file_jobs(doc["jobs"]?)

      gh_section = doc["github"]?.try(&.as_h?) || TOML::Table.new
      github_cfg = GithubConfig.new(
        repo: ENV["CRONLORD_GITHUB_REPO"]? || gh_section["repo"]?.try(&.as_s?),
        branch: ENV["CRONLORD_GITHUB_BRANCH"]? || gh_section["branch"]?.try(&.as_s?) || "main",
        path: ENV["CRONLORD_GITHUB_PATH"]? || gh_section["path"]?.try(&.as_s?) || "cronlord.toml",
        token: ENV["CRONLORD_GITHUB_TOKEN"]? || gh_section["token"]?.try(&.as_s?),
        auto_sync: (ENV["CRONLORD_GITHUB_AUTO_SYNC"]? == "1") ||
                   (gh_section["auto_sync"]?.try(&.as_bool?) || false),
      )

      # Fix 3: Force loopback if configured
      effective_host = host
      if force_loopback && host != "127.0.0.1" && host != "::1" && host != "localhost"
        STDERR.puts "[security] force_loopback is on — overriding host '#{host}' → 127.0.0.1"
        effective_host = "127.0.0.1"
      elsif host == "0.0.0.0" || host == "::"
        STDERR.puts "[security] WARNING: binding to #{host} exposes CronLord to the network."
        STDERR.puts "[security] Set force_loopback = true in [security] or CRONLORD_FORCE_LOOPBACK=1 to override."
      end

      Config.new(
        listen_host: effective_host,
        listen_port: port.to_i32,
        data_dir: data_dir,
        db_path: db_path,
        log_dir: log_dir,
        admin_token: admin_token,
        github_webhook_secret: github_webhook_secret,
        file_jobs: jobs,
        github: github_cfg,
        session_secret: session_secret,
        github_client_id: github_client_id,
        github_client_secret: github_client_secret,
        grimoire_path: grimoire_path,
        allowed_permission_modes: allowed_permission_modes,
        force_loopback: force_loopback,
        allow_private_http_targets: allow_private_http_targets,
        dead_letter_threshold: dead_letter_threshold,
        llm_engines: llm_engines,
      )
    end

    def self.parse_file_jobs_public(raw : TOML::Any?) : Array(FileJob)
      parse_file_jobs(raw)
    end

    private def self.parse_file_jobs(raw : TOML::Any?) : Array(FileJob)
      return [] of FileJob if raw.nil?
      array = raw.as_a? || return [] of FileJob
      array.compact_map do |entry|
        h = entry.as_h? || next
        id = h["id"]?.try(&.as_s?)
        name = h["name"]?.try(&.as_s?) || id
        schedule = h["schedule"]?.try(&.as_s?)
        command = h["command"]?.try(&.as_s?)
        next unless id && name && schedule && command
        FileJob.new(
          id: id,
          name: name,
          schedule: schedule,
          command: command,
          kind: h["kind"]?.try(&.as_s?) || "shell",
          enabled: h["enabled"]?.try(&.as_bool?).nil? ? true : h["enabled"].as_bool,
          category: h["category"]?.try(&.as_s?) || "default",
          timeout_sec: h["timeout_sec"]?.try(&.as_i?) || 0,
          max_concurrent: h["max_concurrent"]?.try(&.as_i?) || 1,
          timezone: h["timezone"]?.try(&.as_s?) || "UTC",
        )
      end
    end
  end
end
