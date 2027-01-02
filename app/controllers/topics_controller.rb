class TopicsController < ApplicationController
  include DraftSidebarLoader

  before_action :set_topic, only: [ :show, :message_batch, :commits_details, :related_details, :commitfest_details, :patchsets_details, :agentic_reviews, :story, :timeline, :participants, :participant, :aware, :read_all, :unread_all, :star, :unstar, :ignore, :unignore, :latest_patchset, :summary, :messages ]
  before_action :require_authentication, only: [ :aware, :read_all, :unread_all, :star, :unstar, :ignore, :unignore, :row_states ]

  TOPIC_LIST_PRELOADS = [ :creator, { creator_person: :default_alias }, { last_sender_person: :default_alias } ].freeze
  ROW_STATES_LIMIT = 50
  MAX_ID = 2**63 - 1
  # a number in a query that the database can not take
  OUT_OF_RANGE = [ ActiveRecord::RangeError, ActiveRecord::ConnectionAdapters::PostgreSQL::Quoting::IntegerOutOf64BitRange ].freeze
  MERGED_REDIRECT_ACTIONS = %w[message_batch commits_details related_details commitfest_details patchsets_details agentic_reviews story timeline participants participant].freeze

  def index
    if user_signed_in? && request.path == root_path
      default_id = current_user.default_saved_search_preference&.saved_search_id
      if default_id && SavedSearch.visible_to(current_user).exists?(default_id)
        return redirect_to search_topics_path(saved_search_id: default_id)
      end
    end

    @search_query = nil
    base_query = Topic.includes(*TOPIC_LIST_PRELOADS).shown_by_default
    base_query = base_query.not_ignored_by(current_user) if user_signed_in?

    apply_cursor_pagination(base_query)
    preload_topic_participants
    preload_commitfest_summaries
    preload_commit_summaries
    preload_ci_statuses
    preload_agentic_summaries
    preload_topic_mailing_lists
    @new_topics_count = 0

    if user_signed_in?
      @personalization = TopicListPersonalization.new(user: current_user, topics: @topics)
      load_visible_tags
    else
      load_guest_note_counts
    end
    load_global_tags unless request.format.turbo_stream?

    load_saved_searches
    @all_mailing_lists = MailingList.order(:display_name)

    respond_to do |format|
      format.html
      format.turbo_stream
    end
  end

  def new_topics_count
    @viewing_since = viewing_since_param

    search_query = if params[:saved_search_id].present?
      base_scope = SavedSearch.visible_to(user_signed_in? ? current_user : nil)
      saved_search = base_scope.find(params[:saved_search_id])
      if params[:team_id].present? && saved_search.scope_team?
        saved_search.resolve_query(team: find_accessible_team(params[:team_id]))
      else
        saved_search.resolve_query
      end
    else
      params[:q]
    end

    base_query = topics_base_query(search_query: search_query)
    @new_topics_count = count_new_topics(base_query, @viewing_since)

    refresh_params = params[:saved_search_id].present? ? { saved_search_id: params[:saved_search_id], team_id: params[:team_id] }.compact : { q: params[:q] }
    refresh_path = search_query.present? ? search_topics_path(**refresh_params) : topics_path

    render partial: "new_topics_banner", locals: { count: @new_topics_count, viewing_since: @viewing_since, refresh_path: refresh_path }
  rescue Parslet::ParseFailed, *OUT_OF_RANGE => e
    render html: helpers.tag.p(format_parse_error(e), role: "alert"), status: :unprocessable_content
  end

  # Rows never disappear here: no not_ignored_by, an ignored
  # topic still gets replaced so its icon stays in sync.
  def row_states
    ids = row_state_topic_ids
    @topics = ids.empty? ? [] : Topic.includes(*TOPIC_LIST_PRELOADS).where(id: ids).to_a

    preload_topic_participants
    preload_commitfest_summaries
    preload_commit_summaries
    preload_ci_statuses
    preload_agentic_summaries
    preload_topic_mailing_lists
    @personalization = TopicListPersonalization.new(user: current_user, topics: @topics)

    respond_to do |format|
      format.turbo_stream
    end
  end

  def show
    @batch_version = MessageBatchVersion.current(@topic.id)
    messages_scope = @topic.messages
      .metadata
      .preload(
        :sender,
        :sender_person,
        { sender_person: :default_alias }
      )

    @messages = messages_scope.order(created_at: :asc).to_a
    @message_numbers = @messages.each_with_index.to_h { |msg, idx| [ msg.id, idx + 1 ] }
    @person_messages_json = @messages.group_by(&:sender_person_id).transform_values { |ms| ms.map { |m| [ m.id, @message_numbers[m.id] ] } }.to_json
    preload_read_state!
    auto_mark_aware!
    load_inline_message_bodies!
    Person.preload_public_visibility([ @topic.creator_person, *@messages.filter_map(&:sender_person) ])
    wire_reply_to_from_loaded_messages!

    build_participants_sidebar_data(messages_scope)
    build_thread_outline(@messages)
    @commitfest_summary = Topics::CommitfestSummary.new(@topic)
    load_commit_summary
    @agentic = AgenticReviews::ThreadReviews.new(@topic)
    @related = Topics::RelatedThreads.new(@topic)
    @triage_run = Triage::Visibility.new(@topic, current_user).page_run
    @triage_param = params[:triage].presence if params[:triage].is_a?(String)
    @classification_param = params[:classification].presence if params[:classification].is_a?(String)
    @classification_state = ClassificationState.find_by(topic_id: @topic.id)
    @classification_node = FeatureGroupTopic.includes(feature_group: :parent).find_by(topic_id: @topic.id)&.feature_group&.surviving
    @lineage = Lineage::ThreadPresenter.new(@topic, ordinals: @message_numbers)
    # lazy object, not a load_* call like its neighbours - the view decides
    # whether anything is needed, so this must not query on its own
    @ci_status = PatchCi::TopicStatus.new(topic: @topic)
    @participant_activity = Topics::ParticipantActivity.new(
      participants: @participants, messages: @messages, message_numbers: @message_numbers,
      viewer_person_id: current_user&.person_id
    )
    @activity_buckets = Topics::ActivityBuckets.new(
      message_times: @messages.map(&:created_at), commit_groups: @commit_summary.groups
    ).buckets
    @unread_count = user_signed_in? ? @messages.count { |m| !@read_message_ids&.dig(m.id) } : 0

    @topic_mailing_lists = @topic.mailing_lists.to_a
    @topic_is_multi_list = @topic_mailing_lists.size > 1

    if @topic_is_multi_list
      msg_ids = @messages.map(&:id)
      mml_records = MessageMailingList.where(message_id: msg_ids).includes(:mailing_list)
      @message_mailing_lists_map = mml_records.group_by(&:message_id)
                                               .transform_values { |mmls| mmls.map(&:mailing_list) }
    end

    load_notes
    if user_signed_in?
      load_star_state
      @drafts_by_parent = current_user.outgoing_drafts
                                       .where.not(status: OutgoingDraft::STATUS_SENT)
                                       .where(topic_id: @topic.id)
                                       .includes(:sender_alias, :created_via_token, :last_edited_via_token)
                                       .index_by(&:reply_to_message_id)
      parents = @messages.index_by(&:id)
      @drafts_by_parent.each do |id, draft|
        draft.association(:reply_to_message).target = parents[id]
      end
      draft_parents = @drafts_by_parent.values.filter_map(&:reply_to_message)
      if draft_parents.any?
        ActiveRecord::Associations::Preloader.new(
          records: draft_parents,
          associations: [ :mailing_lists, { mentions: :alias } ]
        ).call
      end
      @sidebar_drafts = @drafts_by_parent.values
                                          .sort_by { |d| @message_numbers[d.reply_to_message_id] || Float::INFINITY }
    else
      @drafts_by_parent = {}
      @sidebar_drafts = []
    end

    submissions = @messages.select(&:is_patch_submission)
    @latest_patch = submissions.max_by { |message| [ message.created_at, message.id ] }
    return unless @latest_patch

    @patchset_count = submissions.size
    @attachment_message_count = Attachment.joins(:message).where(messages: { topic_id: @topic.id }).distinct.count(:message_id)
    patches = @latest_patch.inline_attachments.select(&:patch_submission_candidate?)
    return if patches.any?(&:preview_excluded?)

    @latest_patchset_stats = patches.each_with_object({ added: 0, removed: 0 }) do |attachment, totals|
      stats = attachment.diff_line_stats
      totals[:added] += stats[:added]
      totals[:removed] += stats[:removed]
    end
  end

  def message_batch
    ids = params[:ids].to_s.split(",").map(&:to_i).reject(&:zero?).first(50)
    return head :bad_request if ids.empty?

    version = request.path_parameters[:batch_version]
    current = version && version == MessageBatchVersion.current(@topic.id)
    @messages = @topic.messages
      .where(id: ids)
      .for_display
      .preload(:sender, :sender_person, { sender_person: :default_alias })
      .order(:created_at)

    # Recheck after the preloads in case a merge or correction committed during the read.
    if current && @messages.to_a.size == ids.uniq.size && @messages.none?(&:pending?) &&
        !@topic.merged? && version == MessageBatchVersion.current(@topic.id)
      expires_in 1.year, public: false
    else
      response.headers["Cache-Control"] = "private, no-store"
    end
    render layout: false
  end

  def commits_details
    load_commit_summary
    @credits = Topics::CreditCounts.new(@commit_summary.groups, sources: commit_credit_sources).by_role
    @llm_commit_shas = Lineage::ThreadPresenter.llm_commit_shas(@topic.id)
    @commit_verdicts = {}
    if @commit_summary.any?
      @lineage = Lineage::ThreadPresenter.new(@topic, ordinals: helpers.lineage_ordinals(@topic))
      @commit_verdicts = @lineage.verdicts_for_groups(@commit_summary) if @lineage.run
    end
    @also_in = Topics::RelatedThreads.new(@topic).also_in(@commit_summary.groups)
    render layout: false
  end

  def related_details
    @related = Topics::RelatedThreads.new(@topic)
    render layout: false
  end

  def commitfest_details
    @commitfest_summary = Topics::CommitfestSummary.new(@topic)
    render layout: false
  end

  def story
    load_thread_index
    @lineage = Lineage::ThreadPresenter.new(@topic, ordinals: @message_numbers)
    return head :not_found unless @lineage.run

    load_commit_summary
    @chapters = Topics::Chapters.new(@messages, commit_groups: @commit_summary.groups)
    @revert_shas = @commit_summary.revert_shas

    render layout: false
  end

  def timeline
    load_thread_index
    preload_read_state!
    notes = Note.active.where(topic: @topic).where.not(message_id: nil)
    @noted_message_ids = notes.visible_to(current_user).distinct.pluck(:message_id).to_set
    @my_noted_message_ids = user_signed_in? ? notes.where(author: current_user).distinct.pluck(:message_id).to_set : Set.new
    load_commit_summary
    build_participants_sidebar_data(nil)
    @chapters = Topics::Chapters.new(@messages, commit_groups: @commit_summary.groups)
    @buckets = Topics::ActivityBuckets.new(message_times: @messages.map(&:created_at), commit_groups: @commit_summary.groups).buckets
    if @chapters.chapters.any?
      first_unread = user_signed_in? && @messages.find { |m| !@read_message_ids&.dig(m.id) }
      @selected_chapter = first_unread ? @chapters.index_of(first_unread.id) : @chapters.chapters.size - 1
    end
    @selected_person = scalar_param(:person).presence&.to_i
    @agentic = AgenticReviews::ThreadReviews.new(@topic)
    render layout: false
  end

  def participants
    load_thread_index
    build_participants_sidebar_data(nil)
    @participant_activity = Topics::ParticipantActivity.new(
      participants: @participants, messages: @messages, message_numbers: @message_numbers,
      viewer_person_id: current_user&.person_id
    )
    @first_last = @messages.group_by(&:sender_person_id).transform_values { |ms| [ ms.first, ms.last ] }
    render layout: false
  end

  def participant
    load_thread_index
    @person = Person.includes(:default_alias, :contributor_memberships).find(params[:person_id])
    @person_messages = @messages.select { |m| m.sender_person_id == @person.id }
    return head :not_found if @person_messages.empty?
    Person.preload_public_visibility([ @person ])

    @frame_id = [ "topic-person-#{@person.id}", "topic-participants-modal" ].include?(params[:frame].to_s) ? params[:frame] : "topic-person-#{@person.id}"
    load_commit_summary
    change_of = @commit_summary.groups.each_with_object({}) { |g, h| g[:commit_ids].each { |id| h[id] = g[:sha] } }
    rows = CommitPerson.where(person_id: @person.id, commit_id: change_of.keys, source: commit_credit_sources)
    @person_credits = rows.group_by(&:role).transform_values { |rs| rs.map { |r| change_of[r.commit_id] }.uniq.size }
    render layout: false
  end

  def patchsets_details
    messages = @topic.messages.metadata.preload(:attachment_metadata, :sender, :sender_person, { sender_person: :default_alias }).order(created_at: :asc).to_a
    Person.preload_public_visibility(messages.filter_map(&:sender_person))

    @message_numbers = messages.each_with_index.to_h { |msg, idx| [ msg.id, idx + 1 ] }
    @patchset_messages = messages.select(&:is_patch_submission).reverse
    @attachment_messages = messages.select { |msg| msg.attachment_metadata.any? }

    branches = PatchBranch.where(topic_id: @topic.id, lineage_only: false).pluck(:message_id, :branch_name, :pushed_at)
    @has_patch_branches = branches.any?
    @patchset_branches = branches.filter_map { |message_id, name, pushed_at| [ message_id, name ] if pushed_at }.to_h
    @lineage_by_message = Lineage::ThreadPresenter.new(@topic, ordinals: @message_numbers).lineage_by_message_id
    @ci_status = PatchCi::TopicStatus.new(topic: @topic)
    @run_tab = params[:tab] == "run"
    @agentic = AgenticReviews::ThreadReviews.new(@topic)

    render layout: false
  end

  def agentic_reviews
    @thread_reviews = AgenticReviews::ThreadReviews.new(@topic)
    @history = @thread_reviews.history
    if current_admin?
      scope = AgenticReview.joins(:message).where(messages: { topic_id: @topic.id, is_patch_submission: true })
      @hidden_reviews = scope.where.not(hidden_at: nil).includes(:agentic_reviewer).order(:reviewed_at, :id).to_a
      @disabled_reviewers = AgenticReviewer.where.not(disabled_at: nil)
                                           .where(id: scope.select(:agentic_reviewer_id)).order(:name).to_a
    end
    render layout: false
  end

  def aware
    last_id = @topic.messages.maximum(:id)
    up_to = scalar_param(:up_to_message_id).presence
    last_id = [ up_to.to_i, last_id ].min if up_to && last_id
    WebDatabaseBudget.authorized { ThreadAwareness.mark_until(user: current_user, topic: @topic, until_message_id: last_id) } if last_id
    respond_to do |format|
      format.json { render json: { status: "ok" } }
      format.html { head :ok }
    end
  end

  def read_all
    first_id = @topic.messages.minimum(:id)
    last_id = @topic.messages.maximum(:id)
    if first_id && last_id
      WebDatabaseBudget.authorized { MessageReadRange.add_range(user: current_user, topic: @topic, start_id: first_id, end_id: last_id) }
      WebDatabaseBudget.authorized { ThreadAwareness.mark_until(user: current_user, topic: @topic, until_message_id: last_id) }
    end

    respond_to do |format|
      format.json { render json: { status: "ok" } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def unread_all
    WebDatabaseBudget.authorized { MessageReadRange.where(user: current_user, topic: @topic).delete_all }

    respond_to do |format|
      format.json { render json: { status: "ok" } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def star
    TopicStar.find_or_create_by!(user: current_user, topic: @topic)
    respond_to do |format|
      format.turbo_stream { render :update_star_state }
      format.json { render json: { starred: true } }
      format.html { redirect_to topic_path(@topic) }
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    respond_to do |format|
      format.turbo_stream { render :update_star_state }
      format.json { render json: { starred: true } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def unstar
    WebDatabaseBudget.authorized { TopicStar.where(user: current_user, topic: @topic).destroy_all }
    respond_to do |format|
      format.turbo_stream { render :update_star_state }
      format.json { render json: { starred: false } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def ignore
    TopicIgnore.find_or_create_by!(user: current_user, topic: @topic)
    respond_to do |format|
      format.turbo_stream { render :update_ignore_state }
      format.json { render json: { ignored: true } }
      format.html { redirect_to topic_path(@topic) }
    end
  rescue ActiveRecord::RecordNotUnique
    respond_to do |format|
      format.turbo_stream { render :update_ignore_state }
      format.json { render json: { ignored: true } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def unignore
    WebDatabaseBudget.authorized { TopicIgnore.where(user: current_user, topic: @topic).destroy_all }
    respond_to do |format|
      format.turbo_stream { render :update_ignore_state }
      format.json { render json: { ignored: false } }
      format.html { redirect_to topic_path(@topic) }
    end
  end

  def latest_patchset
    latest_message = latest_patchset_message
    return head :not_found unless latest_message

    archive = PatchsetArchive.build(
      message: latest_message,
      attachment_number: @topic.chronological_index_of(latest_message),
      host: request.host_with_port
    )
    return head :not_found unless archive

    send_data archive[:data],
              filename: "topic-#{@topic.id}-patchset.tar.gz",
              type: "application/gzip",
              disposition: "attachment"
  end

  def summary
    messages = @topic.messages.order(created_at: :asc)
    message_numbers = messages.each_with_index.to_h { |msg, idx| [ msg.id, idx + 1 ] }

    patchset_messages = @topic.messages
      .where(is_patch_submission: true)
      .preload(:attachments, sender_person: :default_alias, sender: {})
      .order(created_at: :asc)
      .to_a
    Person.preload_public_visibility([ @topic.creator_person, *patchset_messages.filter_map(&:sender_person) ])

    mailing_lists = @topic.mailing_lists.order(:display_name).map do |ml|
      { id: ml.id, identifier: ml.identifier, display_name: ml.display_name }
    end

    patchsets = patchset_messages.map do |msg|
      patch_count = msg.attachments.count(&:patch_submission_candidate?)
      {
        message_id: msg.id,
        message_number: message_numbers[msg.id],
        external_message_id: msg.message_id,
        subject: msg.subject,
        submitted_at: msg.created_at&.iso8601,
        submitted_by: message_sender_payload(msg),
        patch_count: patch_count,
        download_url: message_patchset_url(msg)
      }
    end

    render json: {
      id: @topic.id,
      title: @topic.title,
      url: topic_url(@topic),
      created_at: @topic.created_at&.iso8601,
      last_message_at: @topic.last_message_at&.iso8601,
      message_count: @topic.message_count,
      participant_count: @topic.participant_count,
      creator: topic_creator_payload(@topic),
      mailing_lists: mailing_lists,
      patchsets: patchsets
    }
  end

  def messages
    msgs = @topic.messages
      .preload(:attachments, sender_person: :default_alias, sender: {})
      .order(created_at: :asc)
      .to_a
    Person.preload_public_visibility(msgs.filter_map(&:sender_person))

    payload = msgs.map do |msg|
      attachments = msg.attachments.map do |att|
        {
          id: att.id,
          file_name: att.file_name,
          content_type: att.content_type,
          url: attachment_url(att)
        }
      end

      {
        id: msg.id,
        external_message_id: msg.message_id,
        subject: msg.subject,
        created_at: msg.created_at&.iso8601,
        reply_to_id: msg.reply_to_id,
        sender: message_sender_payload(msg),
        is_patch_submission: msg.is_patch_submission,
        body: msg.body,
        attachments: attachments
      }
    end

    render json: {
      topic_id: @topic.id,
      title: @topic.title,
      messages: payload
    }
  end

  def search
    if params[:saved_search_id].present?
      base_scope = SavedSearch.visible_to(user_signed_in? ? current_user : nil)
      @saved_search = base_scope.find(params[:saved_search_id])
      if params[:team_id].present? && @saved_search.scope_team?
        @saved_search_team = find_accessible_team(params[:team_id])
        @search_query = @saved_search.resolve_query(team: @saved_search_team)
      else
        @search_query = @saved_search.resolve_query
      end
    else
      @search_query = params[:q].to_s.strip
    end

    @viewing_since = viewing_since_param
    @new_topics_count = 0

    if @search_query.blank?
      respond_to do |format|
        format.html { redirect_to topics_path(anchor: "search") }
        format.turbo_stream { redirect_to topics_path(anchor: "search") }
      end
      return
    end

    @search_warnings = []

    begin
      load_search_results(build_search_query(@search_query))
    rescue Parslet::ParseFailed, *OUT_OF_RANGE => e
      @search_error = format_parse_error(e)
      @topics = []
    end

    preload_topic_participants
    preload_commitfest_summaries
    preload_commit_summaries
    preload_ci_statuses
    preload_agentic_summaries
    preload_topic_mailing_lists
    if user_signed_in?
      @personalization = TopicListPersonalization.new(user: current_user, topics: @topics)
      load_visible_tags
    else
      load_guest_note_counts
    end
    load_global_tags unless request.format.turbo_stream?
    load_saved_searches
    @all_mailing_lists = MailingList.order(:display_name)

    respond_to do |format|
      format.html
      format.turbo_stream { render :search }
    end
  end

  private

  def find_accessible_team(id)
    team = Team.find(id)
    raise ActiveRecord::RecordNotFound unless team.accessible_to?(current_user)
    team
  end

  def row_state_topic_ids
    raw = params[:topic_ids]
    raw = [ raw ] unless raw.is_a?(Array)

    raw.filter_map { |id| Integer(id.to_s, 10, exception: false) }
       .select(&:positive?)
       .uniq
       .first(ROW_STATES_LIMIT)
  end

  def topic_creator_payload(topic)
    { name: topic.creator_display_name, email: topic.creator_person&.public_email || topic.creator&.email }
  end

  def message_sender_payload(message)
    { name: message.sender_display_name, email: message.sender_person&.public_email || message.sender&.email }
  end

  def latest_patchset_message
    @latest_patchset_message ||= @topic.messages
      .where(is_patch_submission: true)
      .order(created_at: :desc, id: :desc)
      .preload(:attachments, :sender, sender_person: :default_alias)
      .first
  end

  def load_thread_index
    @messages = @topic.messages.metadata
                      .preload(:sender, :sender_person, { sender_person: :default_alias })
                      .order(created_at: :asc).to_a
    Person.preload_public_visibility(@messages.filter_map(&:sender_person))
    @message_numbers = @messages.each_with_index.to_h { |msg, idx| [ msg.id, idx + 1 ] }
  end

  def set_topic
    scope = Topic.includes(
      :creator,
      :creator_person,
      creator_person: :default_alias
    )
    slug = request.path_parameters[:slug]
    @topic = slug ? scope.find_by!(slug: slug.downcase) : scope.find(params[:id])

    if @topic.merged?
      target = @topic.final_topic
      redirect_to merged_location(target), status: :moved_permanently
      nil
    end
  end

  def merged_location(target)
    return topic_path(target) unless MERGED_REDIRECT_ACTIONS.include?(action_name)

    path = url_for(id: target.id, action: action_name, person_id: request.path_parameters[:person_id], only_path: true)
    [ path, request.query_string.presence ].compact.join("?")
  end

  def build_participants_sidebar_data(_messages_scope)
    participants = @topic.topic_participants
                         .includes(person: [ :default_alias, :contributor_memberships ])
                         .order(message_count: :desc, first_message_at: :asc)
                         .to_a
    Person.preload_public_visibility(participants.filter_map(&:person))

    @participants = participants.map do |tp|
      alias_record = tp.person&.avatar_alias
      next unless alias_record

      {
        alias: alias_record,
        person: tp.person,
        message_count: tp.message_count,
        first_at: tp.first_message_at,
        last_at: tp.last_message_at
      }
    end.compact
  end

  def build_thread_outline(messages)
    children = Hash.new { |h, k| h[k] = [] }
    messages.each do |msg|
      children[msg.reply_to_id] << msg
    end

    @thread_outline = []
    traverse_thread(children, children[nil], 0, 0, @thread_outline)

    # Assign branch colors based on visual sequence: keep color if replying to previous item, otherwise rotate.
    current_color = 0
    @thread_outline.each_with_index do |entry, idx|
      if idx.zero?
        entry[:branch_index] = current_color
        next
      end

      if entry[:branching_point]
        current_color = (current_color + 1) % 6
      end

      entry[:branch_index] = current_color
    end

    assign_branch_segments!
    @has_multiple_branches = @thread_outline.map { |entry| entry[:branch_segment_index] }.uniq.size > 1

    # Build message_id -> branch_index mapping for message rendering
    @message_branch_index = @thread_outline.each_with_object({}) do |entry, hash|
      hash[entry[:message].id] = entry[:branch_index]
    end
  end

  def wire_reply_to_from_loaded_messages!
    messages_by_id = @messages.index_by(&:id)
    @messages.each do |msg|
      target = msg.reply_to_id ? messages_by_id[msg.reply_to_id] : nil
      msg.association(:reply_to).target = target
    end
  end

  def load_inline_message_bodies!
    inline_ids = compute_inline_message_ids
    return if inline_ids.empty?

    full_messages = Message
      .where(id: inline_ids)
      .for_display
      .preload(:sender, :sender_person, { sender_person: :default_alias })
      .index_by(&:id)

    @messages = @messages.map { |msg| full_messages[msg.id] || msg }
  end

  def compute_inline_message_ids
    ids = []
    @messages.each do |msg|
      is_read = user_signed_in? && @read_message_ids&.dig(msg.id)
      next if is_read
      ids << msg.id
      break if ids.size >= 20
    end
    ids
  end

  def preload_read_state!
    return unless user_signed_in?

    ranges = MessageReadRange.where(user: current_user, topic: @topic)
                             .order(:range_start_message_id)
                             .pluck(:range_start_message_id, :range_end_message_id)
    @read_message_ids = {}
    return if ranges.empty?

    @messages.each do |msg|
      @read_message_ids[msg.id] = ranges.any? { |(s, e)| s <= msg.id && msg.id <= e }
    end
  end

  def auto_mark_aware!
    return unless user_signed_in?
    last_id = @messages.last&.id
    ThreadAwareness.mark_until(user: current_user, topic: @topic, until_message_id: last_id) if last_id
  end

  def traverse_thread(children, parent_nodes, depth, branch_depth, outline)
    return if parent_nodes.nil?

    branching_point = parent_nodes.size > 1

    parent_nodes.each do |node|
      has_multiple_children = children[node.id].size > 1
      outline << { message: node, depth: depth, branch_depth: branch_depth, branching_point: branching_point }
      child_branch_depth = branch_depth + (has_multiple_children ? 1 : 0)
      traverse_thread(children, children[node.id], depth + 1, child_branch_depth, outline)
    end
  end

  def assign_branch_segments!
    segment_index = 0
    idx = 0
    message_numbers = @message_numbers || {}

    while idx < @thread_outline.size
      start_idx = idx
      branch_id = @thread_outline[start_idx][:branch_index]

      idx += 1
      idx += 1 while idx < @thread_outline.size && @thread_outline[idx][:branch_index] == branch_id

      segment_size = idx - start_idx
      segment_entries = @thread_outline[start_idx...idx]

      segment_entries.each_with_index do |entry, relative_idx|
        entry[:branch_segment_index] = segment_index
        entry[:branch_start] = relative_idx.zero?
        entry[:branch_end] = relative_idx == segment_size - 1
        entry[:branch_size] = segment_size
        entry[:message_number] = message_numbers[entry[:message].id]
      end

      segment_index += 1
    end
  end

  def apply_cursor_pagination(base_query)
    @viewing_since = viewing_since_param

    @topics = activity_window(base_query, limit: 25, cursor: scalar_param(:cursor),
                              preload: TOPIC_LIST_PRELOADS).load
  end

  # Topics ordered by their latest message as of viewing_since.
  #
  # Aggregating MAX(messages.created_at) cannot be short-circuited by the LIMIT --
  # every group has to be computed before the top N is known. Split on
  # viewing_since instead: topics at or below it read the indexed
  # topics.last_message_at, and only topics that have moved past it need a real
  # MAX, which is bounded by activity since the page loaded.
  #
  # Built from a clean Topic scope rather than by unscoping base_query, whose
  # left_joins would multiply rows again; only its id restriction is wanted.
  def activity_window(base_query, limit:, offset: 0, cursor: nil, select: "topics.*", preload: nil)
    cursor_time, cursor_id = parse_activity_cursor(cursor)
    ids = activity_id_restriction(base_query)

    settled = settled_activity_scope(ids, cursor_time, cursor_id).limit(limit + offset)
    recent = recent_activity_scope(ids, cursor_time, cursor_id)

    candidates = "(#{settled.to_sql}) UNION ALL (#{recent.to_sql})"

    scope = Topic.select("#{select}, activity.last_activity")
                 .from(Arel.sql("(#{candidates}) AS activity"))
                 .joins("INNER JOIN topics ON topics.id = activity.id")
                 .order(Arel.sql("activity.last_activity DESC, activity.id DESC"))
                 .limit(limit)
                 .offset(offset)

    preload ? scope.preload(*preload) : scope
  end

  # Taking only the first limit+offset settled rows is safe: they are ordered by
  # the same key as the merged result, so a settled row outside that prefix can
  # never outrank one inside it.
  def settled_activity_scope(ids, cursor_time, cursor_id)
    scope = activity_base_scope(ids).where(last_message_at: ..@viewing_since)
    scope = scope.where("(topics.last_message_at, topics.id) < (?, ?)", cursor_time, cursor_id) if cursor_time
    scope.select("topics.id, topics.last_message_at AS last_activity")
         .order(Arel.sql("topics.last_message_at DESC, topics.id DESC"))
  end

  def recent_activity_scope(ids, cursor_time, cursor_id)
    scope = activity_base_scope(ids)
              .where("topics.last_message_at > ?", @viewing_since)
              .joins(Arel.sql(ActiveRecord::Base.sanitize_sql_array([ <<~SQL.squish, @viewing_since ])))
                CROSS JOIN LATERAL (
                  SELECT MAX(messages.created_at) AS last_activity
                  FROM messages
                  WHERE messages.topic_id = topics.id AND messages.created_at <= ?
                ) snapshot
              SQL
              .where("snapshot.last_activity IS NOT NULL")
    scope = scope.where("(snapshot.last_activity, topics.id) < (?, ?)", cursor_time, cursor_id) if cursor_time
    scope.select("topics.id, snapshot.last_activity")
  end

  # Merged topics keep a stale last_message_at but own no messages, so the old
  # INNER JOIN on messages dropped them. Ordering by the column would surface
  # them, hence the explicit filter.
  def activity_base_scope(ids)
    scope = Topic.where(merged_into_topic_id: nil)
    ids ? scope.where(id: ids) : scope
  end

  # Search relations left_join commitfest tables and can return a topic more
  # than once; the aggregate used to collapse those rows. Restricting by id
  # subquery keeps the outer scan on topics alone, so it dedupes and stays
  # indexable at the same time.
  def activity_id_restriction(base_query)
    return nil unless activity_query_needs_dedup?(base_query)

    base_query.unscope(:includes, :eager_load, :order, :limit, :offset, :select).select("topics.id")
  end

  def activity_query_needs_dedup?(base_query)
    base_query.where_clause.any? || base_query.joins_values.any? || base_query.left_outer_joins_values.any?
  end

  def parse_activity_cursor(cursor)
    return [ nil, nil ] if cursor.blank?

    cursor_time, cursor_id = cursor.split("_")
    time = parse_time_param(cursor_time)
    time ? [ time, cursor_id.to_i.clamp(0, MAX_ID) ] : [ nil, nil ]
  end

  def parse_time_param(value)
    time = Time.zone.parse(value.to_s)
    # postgres rejects far out timestamps
    time if time&.year&.between?(1000, 9999)
  rescue ArgumentError
    nil
  end

  def load_visible_tags
    @available_note_tags = NoteTag.joins(:note)
                                  .merge(Note.active.visible_to(current_user))
                                  .where(notes: { global: false })
                                  .group(:tag)
                                  .order(Arel.sql("COUNT(*) DESC"))
                                  .limit(20)
                                  .count
  end

  def load_global_tags
    @global_tag_counts = GlobalTag.usage_counts
    @global_tags = GlobalTag.active.to_a.sort_by { |t| [ -@global_tag_counts[t.name].to_i, t.name ] }
  end

  def load_guest_note_counts
    ids = @topics.map(&:id)
    @guest_note_counts = ids.empty? ? {} : Note.global_visible.without_bot.where(topic_id: ids).group(:topic_id).count
  end

  def load_saved_searches
    @saved_searches = if user_signed_in?
      SavedSearch.visible_to_unhidden(current_user).order(:scope, :position, :name)
    else
      SavedSearch.scope_global.order(:position, :name)
    end
  end

  def preload_topic_mailing_lists
    topic_ids = @topics.map(&:id)
    return if topic_ids.empty?

    @topic_mailing_lists_map = TopicMailingList
      .where(topic_id: topic_ids)
      .includes(:mailing_list)
      .group_by(&:topic_id)
      .transform_values { |tmls| tmls.map(&:mailing_list) }
  end

  def preload_topic_participants
    topic_ids = @topics.map(&:id)
    return if topic_ids.empty?

    # Load top 5 participants per topic, plus contributor participants
    all_participants = TopicParticipant
      .where(topic_id: topic_ids)
      .includes(person: [ :default_alias, :contributor_memberships ])
      .to_a

    topic_people = @topics.flat_map { |t| [ t.creator_person, t.last_sender_person ] }
    Person.preload_public_visibility(topic_people + all_participants.filter_map(&:person))

    @topic_participants_map = Hash.new { |h, k| h[k] = { top: [], contributors: [] } }

    # Group by topic and separate into top participants and contributors
    all_participants.group_by(&:topic_id).each do |topic_id, participants|
      sorted = participants.sort_by { |p| [ -p.message_count, p.first_message_at ] }
      @topic_participants_map[topic_id][:top] = sorted.first(5)
      @topic_participants_map[topic_id][:contributors] = sorted.select(&:is_contributor)
      @topic_participants_map[topic_id][:all] = sorted
    end
  end

  def topics_base_query(search_query: nil)
    if search_query.nil?
      scope = Topic.shown_by_default
      return current_user ? scope.not_ignored_by(current_user) : scope
    end

    build_search_query(search_query.to_s.strip)
  end

  def build_search_query(query)
    ast = Search::QueryParser.new.parse(query, limit_terms: true)
    validated = Search::QueryValidator.new(ast).validate
    result = Search::QueryBuilder.new(ast: validated.ast, user: current_user).build
    @search_warnings = validated.warnings + result.warnings
    result.relation
  end

  def viewing_since_param
    parse_time_param(scalar_param(:viewing_since)) || Time.current
  end

  # A topic has a message newer than viewing_since exactly when its latest
  # message is newer, so the indexed column answers this without grouping.
  def count_new_topics(base_query, viewing_since)
    base_query.unscope(:includes, :order, :limit, :offset, :select)
              .where(merged_into_topic_id: nil)
              .where("topics.last_message_at > ?", viewing_since)
              .distinct
              .count(:id)
  end

  def load_notes
    notes = Note.active.visible_to(current_user)
                .where(topic: @topic)
                .includes(
                  :note_tags,
                  { author: { person: :default_alias } },
                  { last_editor: { person: :default_alias } },
                  { note_mentions: :mentionable }
                )
                .order(:created_at)
                .to_a
    Person.preload_safe_public_names(notes.flat_map { |n| [ n.author&.person, n.last_editor&.person ] })

    @notes_by_message = Hash.new { |h, k| h[k] = [] }
    notes.each do |note|
      key = note.message_id || :thread
      @notes_by_message[key] << note
    end
  end

  def load_star_state
    @is_starred = TopicStar.exists?(user: current_user, topic: @topic)
  end

  SEARCH_PAGE_SIZE = 1000
  MAX_LONGPAGE = 20

  def load_search_results(base_relation)
    @viewing_since = viewing_since_param
    longpage = scalar_param(:longpage).to_i.clamp(0, MAX_LONGPAGE)

    entries = execute_search_query(base_relation, longpage)
    sliced = slice_cached_entries(entries, scalar_param(:cursor))

    # Handle pagination to next longpage if needed
    if sliced[:entries].empty? && entries.size >= SEARCH_PAGE_SIZE
      longpage += 1
      entries = execute_search_query(base_relation, longpage)
      sliced = slice_cached_entries(entries, scalar_param(:cursor))
    end

    @current_longpage = longpage
    @topics = hydrate_topics_from_entries(sliced[:entries])
    @topics = [] unless @topics
    @new_topics_count = 0
  end

  def execute_search_query(base_relation, longpage)
    results = activity_window(
      base_relation,
      limit: SEARCH_PAGE_SIZE,
      offset: SEARCH_PAGE_SIZE * longpage,
      select: "topics.id, topics.creator_id"
    ).load

    results.map do |row|
      {
        id: row.id,
        last_activity: row.try(:last_activity)&.to_time || row.try(:created_at)&.to_time
      }
    end
  end

  def format_parse_error(error)
    return error.message if error.is_a?(Search::QueryParser::TooComplex)
    return "A value in the query is out of range" if OUT_OF_RANGE.any? { |type| error.is_a?(type) }

    # Extract user-friendly error message from Parslet error
    cause = error.parse_failure_cause
    if cause
      line = cause.pos.line_and_column.first rescue 1
      "Syntax error at position #{line}: #{cause.message}"
    else
      "Invalid search syntax"
    end
  rescue StandardError
    "Invalid search syntax"
  end

  def preload_commitfest_summaries
    topic_ids = @topics.map(&:id)
    @commitfest_summaries = Topic.commitfest_summaries(topic_ids)
  end

  def preload_commit_summaries
    topic_ids = @topics.select { |topic| topic.commit_count.to_i.positive? }.map(&:id)
    @commit_summaries = Topic.commit_summaries(topic_ids)
  end

  def preload_ci_statuses
    @ci_repo_state = PatchCiRepoState.current
    @ci_statuses = PatchCi::CurrentPatchsets.new(repo_state: @ci_repo_state)
                                            .load(@topics.map(&:id))
  end

  def preload_agentic_summaries
    @agentic_summaries = AgenticReviews::TopicSummaries.load(@topics.map(&:id))
  end

  def load_commit_summary
    commits = Commit.for_topic(@topic.id, sources: CommitTopic::SOURCES).to_a
    @commit_summary = Topics::CommitSummary.new(commits, credit_sources: commit_credit_sources)
  end

  def slice_cached_entries(entries, cursor_param)
    return { entries: entries.first(25) } unless cursor_param.present?

    cursor_time_str, cursor_id_str = cursor_param.split("_")
    cursor_time = parse_time_param(cursor_time_str)
    return { entries: entries.first(25) } unless cursor_time
    cursor_id = cursor_id_str.to_i

    start_index = entries.find_index do |entry|
      entry_time = entry[:last_activity]
      next false unless entry_time
      (entry_time < cursor_time) || (entry_time == cursor_time && entry[:id].to_i < cursor_id)
    end

    start_index ||= entries.size
    { entries: entries.drop(start_index).first(25) }
  end

  def hydrate_topics_from_entries(entries)
    ids = entries.map { |e| e[:id] }
    return [] if ids.empty?

    topics_map = Topic.includes(*TOPIC_LIST_PRELOADS).where(id: ids).index_by(&:id)
    entries.filter_map do |entry|
      topic = topics_map[entry[:id]]
      next unless topic
      last_activity = entry[:last_activity]
      topic.define_singleton_method(:last_activity) { last_activity }
      topic
    end
  end
end
