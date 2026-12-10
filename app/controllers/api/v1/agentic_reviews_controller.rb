module Api
  module V1
    # An agentic reviewer's summary of one patchset. Reviewer tokens only.
    class AgenticReviewsController < BaseController
      self.reviewer_tokens = true

      before_action :require_token
      before_action :require_reviewer_token

      query_params :rfc_message_id, on: %i[show destroy]

      rescue_from AgenticReviews::Submit::Invalid do |e|
        render_error :invalid_body, e.message
      end

      rescue_from AgenticReviews::Submit::UnknownCategory do |e|
        render_error :unknown_category, e.message
      end

      rescue_from AgenticReviews::Submit::NotAPatchset do |e|
        render_error :not_a_patchset, e.message
      end

      rescue_from AgenticReviews::Submit::MessageNotFound do |e|
        render_error :not_found, e.message
      end

      rescue_from AgenticReviews::Submit::HiddenByAdmin do |e|
        render_error :hidden_by_admin, e.message
      end

      rescue_from AgenticReviews::Submit::ReviewerDisabled do |e|
        render_error :reviewer_disabled, e.message
      end

      def show
        AgenticReviews::Submit.ensure_enabled!(reviewer)
        review = stored_review
        render json: { review: AgenticReviewSerializer.new(review, context).full }
      end

      def update
        raise Api::RequestBody::UnsupportedMediaType unless request.media_type == Api::RequestBody::MEDIA_TYPE
        # Rails wraps other JSON values into a hash
        raise Api::RequestBody::Invalid, "the body must be a JSON object" unless request.raw_post.lstrip.start_with?("{")

        result = AgenticReviews::Submit.call(reviewer: reviewer, payload: request.request_parameters)
        render json: { review: AgenticReviewSerializer.new(result.review, context).brief },
               status: result.created ? :created : :ok
      end

      def destroy
        deleted = AgenticReviews::Submit.delete(reviewer: reviewer, rfc_message_id: rfc_message_id_param)
        return render_error(:not_found, "No review of this reviewer for that message") unless deleted

        head :no_content
      end

      private

      def require_reviewer_token
        return if current_token.reviewer_token?

        render_error :wrong_token_scope, "This endpoint needs an agentic reviewer token"
      end

      def reviewer
        current_token.agentic_reviewer
      end

      def rfc_message_id_param
        value = string_param(:rfc_message_id, max: AgenticReviews::Submit::MAX_RFC_MESSAGE_ID).to_s.strip
        raise Api::InvalidParameter, "rfc_message_id is required" if value.delete_prefix("<").delete_suffix(">").blank?

        value
      end

      def stored_review
        message = AgenticReviews::Submit.find_message(rfc_message_id_param)
        review = message && AgenticReview.preload(:findings).find_by(agentic_reviewer_id: reviewer.id, message_id: message.id)
        raise ActiveRecord::RecordNotFound unless review

        review
      end
    end
  end
end
