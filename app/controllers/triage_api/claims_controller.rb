module TriageApi
  class ClaimsController < BaseController
    RESULT_FIELDS = (::Triage::Claims::RESULT_FIELDS + %i[error_message stderr_tail duration_s]).freeze

    def create
      phases = Array(params[:phases]).presence || ::Triage::Queue::PHASES
      unknown = phases - ::Triage::Queue::PHASES
      return render json: { error: "unknown phases #{unknown.join(', ')}" }, status: :unprocessable_content if unknown.any?

      run = ::Triage::Claims.claim(worker: params.require(:worker), phases: phases)
      return head :no_content unless run
      render json: { run_id: run.id, topic_id: run.topic_id, mode: run.phase, prompt_version: run.prompt_version },
             status: :created
    end

    def bundle
      path = ::Triage::Claims.bundle_tar(run)
      send_file path, type: "application/gzip", filename: "#{run.id}.tar.gz"
    end

    def heartbeat
      ::Triage::Claims.heartbeat!(run)
      head :no_content
    end

    def result
      fields = RESULT_FIELDS.to_h { |k| [ k, params[k] ] }.compact
      fields[:timed_out] = ActiveModel::Type::Boolean.new.cast(params[:timed_out]) || false
      result_path = params[:result].respond_to?(:path) ? params[:result].path : nil
      ::Triage::Claims.result!(run, fields, result_path: result_path, files: uploaded_files)
      render json: { status: run.status, error: run.error, failure_kind: run.failure_kind, held: run.held }
    end

    def destroy
      ::Triage::Claims.release!(run)
      head :no_content
    end

    private

    def uploaded_files
      files = params[:files]
      return {} unless files.respond_to?(:each_pair)

      files.each_pair.with_object({}) do |(name, file), out|
        out[name.to_s] = file.path if file.respond_to?(:path)
      end
    end

    def run = @run ||= TriageRun.find(params[:id])
  end
end
