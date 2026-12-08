import Foundation
import CoreGraphics

/// Pure, unit-testable multi-screen geometry helpers (F-12, F-15).
public enum WindowGeometry {
    /// Selects the screen with the largest intersection area with `candidate`,
    /// falling back to `fallbackScreen` or the first screen, and safely clamps `candidate`
    /// inside its visible bounds without bound inversion when oversized.
    public static func clampedFrame(
        _ candidate: CGRect,
        screens: [CGRect],
        fallbackScreen: CGRect? = nil,
        margin: CGFloat = WidgetLayoutMetrics.clampMargin
    ) -> CGRect {
        guard !screens.isEmpty else { return candidate }

        let targetScreen: CGRect
        if let best = screens.max(by: { lhs, rhs in
            intersectionArea(candidate, lhs) < intersectionArea(candidate, rhs)
        }), intersectionArea(candidate, best) > 0 {
            targetScreen = best
        } else if let fallbackScreen {
            targetScreen = fallbackScreen
        } else {
            targetScreen = screens[0]
        }

        var result = candidate

        // Safe horizontal clamp (guard against minX > maxX when window is wider than screen).
        let minX = targetScreen.minX + margin
        let maxX = targetScreen.maxX - result.width - margin
        if minX <= maxX {
            result.origin.x = min(max(result.origin.x, minX), maxX)
        } else {
            result.origin.x = targetScreen.minX + (targetScreen.width - result.width) / 2.0
        }

        // Safe vertical clamp (anchor to top edge when window is taller than screen).
        let minY = targetScreen.minY + margin
        let maxY = targetScreen.maxY - result.height - margin
        if minY <= maxY {
            result.origin.y = min(max(result.origin.y, minY), maxY)
        } else {
            result.origin.y = targetScreen.maxY - result.height - margin
        }

        return result
    }

    public static func topRightOrigin(
        size: CGSize,
        visibleFrame: CGRect,
        margin: CGFloat = WidgetLayoutMetrics.screenMargin
    ) -> CGPoint {
        CGPoint(
            x: visibleFrame.maxX - size.width - margin,
            y: visibleFrame.maxY - size.height - margin
        )
    }

    public static func originFromTopAnchor(
        anchor: CGPoint,
        height: CGFloat
    ) -> CGPoint {
        CGPoint(x: anchor.x, y: anchor.y - height)
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        return inter.width * inter.height
    }
}
