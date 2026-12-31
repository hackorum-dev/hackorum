require "net/http"

module OAuth
  module GoogleHttp
    def self.post_form(url, params)
      uri = URI(url)
      request = Net::HTTP::Post.new(uri)
      request.set_form_data(params)
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, write_timeout: 10, read_timeout: 15) do |http|
        http.request(request)
      end
    end
  end
end
