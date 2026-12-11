// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import { Turbo } from "@hotwired/turbo-rails"
import "controllers"
import "frame_retry"

Turbo.StreamActions.visit = function () {
  Turbo.visit(this.getAttribute("url"))
}
