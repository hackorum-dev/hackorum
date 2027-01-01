# frozen_string_literal: true

class NotesController < ApplicationController
  before_action :require_authentication
  before_action :set_note, only: [ :update, :destroy ]

  def create
    topic = Topic.find(note_params[:topic_id]).final_topic
    message = resolve_message(topic)
    note = NoteBuilder.new(author: current_user).create!(topic:, message:, body: note_params[:body])

    redirect_to topic_path(topic, anchor: note_anchor(note)), notice: "Note added"
  rescue NoteBuilder::Error, ActiveRecord::RecordInvalid => e
    keep_refused_note(e.message)
    redirect_back fallback_location: topic_path(topic)
  end

  def update
    return if performed?

    NoteBuilder.new(author: current_user).update!(note: @note, body: note_params[:body])

    redirect_to topic_path(@note.topic, anchor: note_anchor(@note)), notice: "Note updated"
  rescue NoteBuilder::Error, ActiveRecord::RecordInvalid => e
    keep_refused_note(e.message, note_id: @note.id)
    redirect_back fallback_location: topic_path(@note.topic)
  end

  def destroy
    return if performed?

    WebDatabaseBudget.authorized do
      @note.transaction do
        @note.update!(deleted_at: Time.current)
        @note.note_mentions.delete_all
        @note.note_tags.delete_all
        @note.activities.update_all(hidden: true)
      end
    end

    redirect_back fallback_location: topic_path(@note.topic), notice: "Note deleted"
  end

  private

  # the flash is in the session cookie, and a browser takes only 4 KB
  FLASH_BODY_LIMIT = 1000

  def keep_refused_note(error, **ids)
    error = error.truncate(200)
    body = note_params[:body].to_s
    if body.to_json.bytesize > FLASH_BODY_LIMIT
      body = nil
      error += " The note was too long to keep here, go back in the browser to get the text."
    end
    flash[:alert] = error
    flash[:note_error] = {
      body:,
      message_id: note_params[:message_id].to_s.first(20).presence,
      topic_id: note_params[:topic_id].to_s.first(20),
      error:,
      **ids
    }
  end

  def set_note
    @note = Note.visible_to(current_user).find_by(id: params[:id]) ||
      Note.where(author: current_user).where.not(deleted_at: nil).find(params[:id])
    if @note.deleted_at?
      redirect_back fallback_location: topic_path(@note.topic), alert: "Note has been deleted"
      return
    end
    unless @note.editable_by?(current_user)
      redirect_back fallback_location: topic_path(@note.topic), alert: "You can edit or delete your own notes"
      nil
    end
  end

  def note_params
    params.require(:note).permit(:body, :topic_id, :message_id)
  end

  def resolve_message(topic)
    return nil if note_params[:message_id].blank?
    topic.messages.find(note_params[:message_id])
  end

  def note_anchor(note)
    if note.message_id
      view_context.message_dom_id(note.message)
    else
      "thread-notes"
    end
  end
end
