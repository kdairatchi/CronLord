require "http/client"
require "json"

module CronLord
  module Runner
    # OpenAI-compatible LLM runner. Works with Ollama, LM Studio, and any
    # OpenAI-compatible API. The job command is the prompt; the engine is
    # selected by job.args["llm_engine"] matching a [llm.<name>] config block.
    #
    # Response is streamed line-by-line into the run log. The full assistant
    # reply is also written as a single stdout line at the end for downstream
    # consumers that read the log as structured output.
    class LLM
      TIMEOUT_SEC = 120

      def self.run(job : Job, run : Run, buffer : LogBuffer, config : Config) : Int32
        engine_name = job.args["llm_engine"]?.try(&.as_s?) || "ollama"
        engine = config.llm_engines[engine_name]?
        unless engine
          available = config.llm_engines.keys.join(", ")
          buffer.write("[llm] engine '#{engine_name}' not configured. Available: #{available.empty? ? "(none)" : available}", :meta)
          run.mark_finished("fail", 1, "llm engine '#{engine_name}' not found")
          return 1
        end

        prompt = job.command
        model = job.args["model"]?.try(&.as_s?) || engine.model
        system_prompt = job.args["system_prompt"]?.try(&.as_s?)
        max_tokens = job.args["max_tokens"]?.try(&.as_i?) || 2048
        temperature = job.args["temperature"]?.try(&.as_f?) || 0.2

        buffer.write("$ llm:#{engine_name} model=#{model} (#{prompt.size} chars)", :meta)

        messages = [] of Hash(String, String)
        if system_prompt
          messages << {"role" => "system", "content" => system_prompt}
        end
        messages << {"role" => "user", "content" => prompt}

        body = {
          "model"       => model,
          "messages"    => messages,
          "max_tokens"  => max_tokens,
          "temperature" => temperature,
          "stream"      => false,
        }.to_json

        uri = URI.parse(engine.url.chomp("/") + "/chat/completions")
        client = HTTP::Client.new(host: uri.host.not_nil!, port: uri.port || 80, tls: uri.scheme == "https")
        timeout = (job.timeout_sec > 0 ? job.timeout_sec : TIMEOUT_SEC).seconds
        client.connect_timeout = timeout
        client.read_timeout = timeout

        headers = HTTP::Headers{
          "Content-Type" => "application/json",
          "Accept"       => "application/json",
        }
        if key = engine.api_key
          headers["Authorization"] = "Bearer #{key}"
        end

        path = uri.path.empty? ? "/chat/completions" : uri.path
        response = client.post(path, headers: headers, body: body)

        unless response.success?
          buffer.write("[llm] HTTP #{response.status_code}: #{response.body[0, 500]}", :stderr)
          run.mark_finished("fail", response.status_code, "HTTP #{response.status_code}")
          return 1
        end

        parsed = JSON.parse(response.body)
        content = parsed["choices"]?.try(&.[0]?).try(&.["message"]?).try(&.["content"]?).try(&.as_s?) || ""

        content.each_line { |line| buffer.write(line, :stdout) }

        # Write the full response as JSON on stdout for structured consumers
        buffer.write(response.body, :stdout)

        run.mark_finished("success", 0)
        0
      rescue ex : IO::Error | Socket::Error | JSON::ParseException
        buffer.write("[llm] #{ex.class}: #{ex.message}", :stderr) rescue nil
        run.mark_finished("fail", 1, ex.message)
        1
      ensure
        buffer.close rescue nil
      end
    end
  end
end
