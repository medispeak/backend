# Action Dispatch parses JSON before controller authentication. On malformed
# JSON it logs the raw POST body at debug level. Keep these inputs out of
# Rails params entirely. InferenceController reads bounded JSON after auth.
class InferenceRequest
  def initialize(app)
    @app = app
  end

  def call(env)
    if env["PATH_INFO"].match?(%r{\A/api/v2/inference(?:[/.]|\z)})
      ActionDispatch::Request.new(env).request_parameters = {}
      if env["QUERY_STRING"].present?
        env["medispeak.inference_query"] = true
        env["QUERY_STRING"] = ""
      end
    end
    @app.call(env)
  end
end

Rails.application.config.middleware.insert_before Rack::MethodOverride, InferenceRequest
