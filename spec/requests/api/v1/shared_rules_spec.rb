require "rails_helper"

# what BaseController does for every operation
RSpec.describe "API v1 shared rules", type: :request do
  let(:user) { create(:user) }
  let(:reviewer) { create(:agentic_reviewer, user: user) }
  let(:draft) { create(:outgoing_draft, user: user) }
  let(:operations) { OpenapiHelper.operation_actions }

  def url(template, query = nil)
    path = "/api/v1" + template.gsub("{id}", draft.id.to_s).gsub("{email}", "a%40example.org").gsub(/\{\w+\}/, "1")
    query ? "#{path}?#{query}" : path
  end

  def auth(template)
    template == "/agentic_reviews" ? bearer(user, agentic_reviewer: reviewer) : bearer(user)
  end

  def with_callback?(controller, name)
    controller._process_action_callbacks.any? { |callback| callback.filter == name && callback.kind == :before }
  end

  def expect_error_on(label, status, code, message = nil)
    expect(response).to have_http_status(status), "#{label}: #{response.status} #{response.body}"
    expect(error_code).to eq(code), label
    expect(error["message"]).to eq(message), label if message
  end

  it "refuses an unknown query parameter and a blank declared one" do
    operations.each do |(template, verb), (controller, action)|
      process verb.to_sym, url(template, "zz=1")
      expect_error_on("#{verb} #{template}", :bad_request, "invalid_parameter", "unknown parameter: zz")

      controller.allowed_query_params.fetch(action, []).each do |name|
        process verb.to_sym, url(template, "#{name}=")
        expect_error_on("#{verb} #{template} #{name}", :bad_request, "invalid_parameter", "#{name} must not be blank")
      end
    end

    process :get, url("/topics", "limit=%09%20")
    expect_error_on("whitespace", :bad_request, "invalid_parameter", "limit must not be blank")
    process :get, url("/topics", "#{'x' * 300}=1")
    expect_error_on("long name", :bad_request, "invalid_parameter", "unknown parameter: #{'x' * 100}")
    %w[format=json controller=x action=show id=1].each do |query|
      process :get, url("/topics/{id}", query)
      expect_error_on(query, :bad_request, "invalid_parameter")
    end
  end

  it "wants a token where the data is the caller's" do
    needing = operations.select { |_, (controller, _)| with_callback?(controller, :require_token) }

    expect(needing.keys.map { |template, verb| "#{verb.upcase} #{template}" }).to match_array([
      "GET /agentic_reviews", "PUT /agentic_reviews", "DELETE /agentic_reviews",
      "GET /drafts", "POST /drafts", "GET /drafts/{id}", "PATCH /drafts/{id}", "DELETE /drafts/{id}",
      "POST /drafts/{id}/attachments", "DELETE /drafts/{id}/attachments/{attachment_id}",
      "GET /me", "GET /me/activities", "GET /me/saved_searches"
    ])
    needing.each_key do |template, verb|
      process verb.to_sym, url(template), params: (verb == "get" || verb == "delete" ? nil : "{}"), headers: json({})
      expect_error_on("#{verb} #{template}", :unauthorized, "token_required")
      expect(response.headers["WWW-Authenticate"]).to eq("Bearer")
    end
  end

  it "refuses a token it does not know everywhere it reads one" do
    operations.each do |(template, verb), (controller, _)|
      next unless with_callback?(controller, :authenticate_token)

      process verb.to_sym, url(template), headers: { "Authorization" => "Bearer hko_nope" }
      expect_error_on("#{verb} #{template}", :unauthorized, "invalid_token")
      expect(response.headers["WWW-Authenticate"]).to eq("Bearer")
    end
  end

  it "takes a body as JSON only" do
    with_body = operations.keys.select { |_, verb| OpenapiHelper::BODY_VERBS.include?(verb) }
    expect(with_body.size).to eq(4)

    with_body.each do |template, verb|
      [ "text/plain", "application/x-www-form-urlencoded", nil ].each do |type|
        headers = auth(template).merge("Content-Type" => type).compact
        process verb.to_sym, url(template), params: { subject: "x", reply_to_message_id: 1 }.to_json, headers: headers
        expect_error_on("#{verb} #{template} #{type.inspect}", :unsupported_media_type, "unsupported_media_type")
      end
    end
    expect(OutgoingDraft.where.not(id: draft.id)).to be_empty
  end

  it "binds cursors to the caller on the lists whose rows depend on the caller" do
    bound = operations.select { |_, (controller, action)| controller.caller_bound_actions.include?(action) }

    expect(bound.keys).to match_array([ [ "/drafts", "get" ], [ "/me/activities", "get" ], [ "/topics", "get" ], [ "/topics/{id}/notes", "get" ] ])
  end

  it "fails a GET that tries to write" do
    allow(MailingList).to receive(:order).and_wrap_original do |original, *args|
      create(:mailing_list, identifier: "sneaky")
      original.call(*args)
    end

    expect { get "/api/v1/mailing_lists" }.to raise_error(ActiveRecord::ReadOnlyError)
    expect(MailingList.where(identifier: "sneaky")).to be_empty
  end

  it "reads query parameters only through the checked readers" do
    path_names = Rails.application.routes.routes.flat_map { |route| route.path.names }.uniq
    allowed = path_names + %w[format limit cursor name]

    Dir[Rails.root.join("app/controllers/api/**/*.rb")].each do |file|
      source = File.read(file)
      read = source.scan(/\bparams\[:?(\w+)\]/).flatten
      expect(read - allowed).to eq([]), file
      expect(source).not_to match(/\bparams\.(?!key\?)\w+/), file
    end
  end
end
