import AppKit

/// B5 飞梭. Center the 100 × 60 artwork on a square without stretching the loops.
@MainActor enum LongRunMark {
    static func svg(template: Bool = false) -> String {
        let ink = template ? "#000000" : "#171717"
        return """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 -20 100 100" width="1024" height="1024">
              <title>LongRun</title>
              <defs>
                <linearGradient id="weave" x1="0" y1="0" x2="1" y2="0">
                  <stop offset="0.26" stop-color="\(ink)"/>
                  <stop offset="0.5" stop-color="\(ink)" stop-opacity="0.2"/>
                  <stop offset="0.74" stop-color="\(ink)"/>
                </linearGradient>
              </defs>
              <g transform="matrix(1 0 -0.404026 1 12 0)" fill="none" stroke-width="10"
                 stroke-linejoin="round" stroke-linecap="round">
                <path d="M10 30C10 17 15 10 25 10C37 10 41 20 50 30S63 50 75 50C85 50 90 43 90 30"
                      stroke="url(#weave)"/>
                <path d="M10 30C10 43 15 50 25 50C37 50 41 40 50 30S63 10 75 10C85 10 90 17 90 30"
                      stroke="\(ink)"/>
              </g>
            </svg>
            """
    }

    static let image = NSImage(data: Data(svg().utf8))!
    static let template: NSImage = {
        let image = NSImage(data: Data(svg(template: true).utf8))!
        image.size = NSSize(width: 21, height: 21)
        image.isTemplate = true
        return image
    }()
}
