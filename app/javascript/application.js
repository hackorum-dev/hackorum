// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import { Turbo } from "@hotwired/turbo-rails"
import "controllers"
import "request_limit"
import "frame_retry"
import "umami_human"

Turbo.StreamActions.visit = function () {
  Turbo.visit(this.getAttribute("url"))
}
