class AttachmentsController < ApplicationController
  TEXT_TYPE = "text/plain; charset=utf-8".freeze
  BINARY_TYPE = "application/octet-stream".freeze

  def show
    attachment = Attachment.find(params[:id])
    data = attachment.decoded_body
    return head :not_found unless data

    filename = attachment.file_name.presence || "attachment-#{attachment.id}"
    content_type = attachment.text? ? TEXT_TYPE : BINARY_TYPE

    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data data, filename: filename, type: content_type, disposition: "attachment"
  end

  def content
    @attachment = Attachment.for_preview(individual: true).find(params[:id])
    render layout: false
  end
end
