# Pin npm packages by running ./bin/importmap

pin "application"
pin "frame_retry"
pin "request_limit"
pin "umami_human"
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js"
pin_all_from "app/javascript/controllers", under: "controllers"
pin "echarts", to: "echarts.js", preload: false # 5.5.1, dist/echarts.esm.min.js
pin "d3-hierarchy", to: "d3-hierarchy.js", preload: false # 3.1.3, dist/d3-hierarchy.min.mjs
pin "vega-embed", to: "vega-embed.js", preload: false # vega 5.25.0, vega-lite 5.16.3, vega-embed 6.22.2, vega-interpreter 1.2.1
