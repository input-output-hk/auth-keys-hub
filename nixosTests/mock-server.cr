require "http/server"
require "json"

# Mock HTTP server for GitHub and GitLab APIs
class MockServer
  enum FailureMode
    FailOnce
    RateLimited
    FailAlways
  end

  def initialize(@responses_dir : String)
    @request_counts = Hash(String, Int32).new(0)
  end

  def http_server
    HTTP::Server.new do |context|
      handle_request(context)
    rescue ex
      context.response.status = HTTP::Status::INTERNAL_SERVER_ERROR
      context.response.print "Error: #{ex.message}"
    end
  end

  def handle_request(context)
    path = context.request.path
    host = context.request.headers["Host"]? || ""

    request_key = "#{host}#{path}"
    count = (@request_counts[request_key] += 1)

    mode = FailureMode.parse?(host.split(':', 2).first.rchop("-github"))

    case mode
    when .nil?
      handle_normal_request(context)
    when .fail_once?
      if count <= 1
        context.response.status = HTTP::Status::SERVICE_UNAVAILABLE
        context.response.print "503 Service Unavailable (fail-once, attempt #{count})"
        return
      end
      handle_normal_request(context)
    when .rate_limited?
      context.response.status = HTTP::Status::TOO_MANY_REQUESTS
      context.response.headers["Retry-After"] = "60"
      context.response.print "429 Too Many Requests"
    when .fail_always?
      context.response.status = HTTP::Status::SERVICE_UNAVAILABLE
      context.response.print "503 Service Unavailable (fail-always)"
    end
  end

  def handle_normal_request(context)
    path = context.request.path
    host = context.request.headers["Host"]? || ""

    # Fail a subset of requests to exercise incomplete refreshes.
    if (match = host.match(/^break-(?<name>[a-z]+)/)) && path.includes?(match["name"])
      context.response.status = HTTP::Status::SERVICE_UNAVAILABLE
      context.response.print "503 Service Unavailable (break-#{match["name"]})"
      return
    end

    response_data =
      case path
      when %r{^/(alice|bob|carol)\.keys$}
        {file: "github/#{$1}.keys", type: "text/plain"}
      when %r{^/api/v3/orgs/testorg/teams/testteam/members$}
        {file: "github/teams-page1.json", type: "application/json"}
      when %r{^/api/v4/users/([0-9]+)/keys$}
        {file: "gitlab/#{$1}-keys.json", type: "application/json"}
      when "/api/v4/users"
        if (name = context.request.query_params["username"]?) && name.matches?(/\A[a-zA-Z0-9]+\z/)
          {file: "gitlab/#{name.downcase}-user.json", type: "application/json"}
        end
      when "/api/v4/groups/testgroup/members/all"
        {file: "gitlab/group-page1.json", type: "application/json"}
      end

    if response_data
      file_path = File.join(@responses_dir, response_data[:file])
      if page = context.request.query_params["page"]?.try(&.to_i)
        file_path += ".#{page}" unless page == 1
      end
      if File.file?("#{file_path}.disconnect")
        # Discard the response output so the connection closes before headers.
        context.response.output = IO::Memory.new
        context.response.headers["Connection"] = "close"
        return
      end
      if File.exists?(file_path)
        host_path = "#{file_path}.host"
        query_path = "#{file_path}.query"
        if (File.file?(host_path) && host != File.read(host_path).strip) ||
           (File.file?(query_path) && context.request.query != File.read(query_path).strip)
          context.response.status = HTTP::Status::BAD_REQUEST
          return
        end
        context.response.content_type = response_data[:type]
        if File.file?("#{file_path}.status")
          context.response.status_code = File.read("#{file_path}.status").strip.to_i
        end
        link_path = "#{file_path}.link"
        if File.file?(link_path)
          context.response.headers["Link"] = File.read(link_path).strip
        end
        next_page_path = "#{file_path}.next"
        if File.file?(next_page_path)
          context.response.headers["X-Next-Page"] = File.read(next_page_path).strip
        end
        length_path = "#{file_path}.length"
        if File.file?(length_path)
          context.response.headers["Content-Length"] = File.read(length_path).strip
          context.response.headers["Connection"] = "close"
        end
        context.response.print File.read(file_path)
      else
        context.response.status = HTTP::Status::NOT_FOUND
        context.response.print path.ends_with?(".keys") ? "Not Found" : "Mock file not found: #{file_path}"
      end
    else
      context.response.status = HTTP::Status::NOT_FOUND
      context.response.print "No mock response for: #{host}#{path}"
    end
  end
end

{% unless @top_level.has_constant?("Spec") %}
  port = (ARGV[0]? || "8080").to_i
  responses_dir = ARGV[1]? || "./mock-responses"

  puts "Starting mock server on port #{port}"
  puts "Serving responses from: #{responses_dir}"

  MockServer.new(responses_dir).http_server.listen("0.0.0.0", port)
{% end %}
