module ApiHelpers
  def body
    JSON.parse(response.body)
  end

  def data
    body["data"]
  end

  def ids
    data.map { |row| row["id"] }
  end

  def error
    body.fetch("error")
  end

  def error_code
    body.dig("error", "code")
  end

  def bearer(owner, name: "laptop", **options)
    { "Authorization" => "Bearer #{ApiToken.issue!(user: owner, name: name, **options).last}" }
  end

  def json(headers)
    headers.merge("Content-Type" => "application/json")
  end

  def expect_error(status, code, message = nil)
    expect(response).to have_http_status(status)
    expect(error["code"]).to eq(code)
    expect(error["message"]).to match(message) if message
  end

  # the block adds rows; the GET after it must run as many queries as the one before. Returns its queries.
  def expect_constant_queries(path, headers: {}, params: {})
    # the first use of a token writes to it
    get path, params: params, headers: headers
    before = captured_queries { get path, params: params, headers: headers }
    expect(response).to have_http_status(:ok)
    yield
    after = captured_queries { get path, params: params, headers: headers }
    expect(response).to have_http_status(:ok)
    expect(after.size).to eq(before.size), "#{path}: #{before.size} queries before, #{after.size} after"
    after
  end
end

RSpec.configure do |config|
  config.include ApiHelpers, openapi: true
end
