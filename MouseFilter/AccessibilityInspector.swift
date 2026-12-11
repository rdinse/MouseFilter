import AppKit
import Foundation

extension CGRect {
  // Calculate the closest point on the skeleton of the rectangle.
  func closestPointOnSkeleton(to point: CGPoint) -> CGPoint {
    if (self.width > self.height) {
      let x = max(self.origin.x + self.height / 2, min(point.x, self.origin.x + self.width - self.height / 2))
      return CGPoint(x: x, y: self.origin.y + self.height / 2)
    } else {
      let y = max(self.origin.y + self.width / 2, min(point.y, self.origin.y + self.height - self.width / 2))
      return CGPoint(x: self.origin.x + self.width / 2, y: y)
    }
  }
}

class RectDrawingView: NSView {
  var rects: [CGRect] = []
  
  override func draw(_ dirtyRect: NSRect) {
    NSColor.red.set()
    for rect in rects {
      NSBezierPath(rect: NSRect(
        x: rect.origin.x,
        y: self.frame.height - rect.origin.y - rect.height,
        width: rect.width,
        height: rect.height
      )).stroke()
    }
  }
}

class AccessibilityInspector {

  var maximumUIElementSize = CGFloat(45);
  // public var clickableElementRects: [CGRect] = []
  // public var clickableElements: [AXUIElement] = []

  // Private atomic wrapper class for thread-safe reads
  private class Atomic<T> {
    private let queue = DispatchQueue(label: "com.app.atomic")
    private var _value: T
    
    init(_ value: T) {
      self._value = value
    }
    
    var value: T {
      get { queue.sync { _value } }
      set { queue.sync { _value = newValue } }
    }
  }
  
  // Storage using atomic reference to immutable array
  private let _clickableElementRectsRef = Atomic<[CGRect]>([])
  
  // Fast, synchronous read access for event tap handlers
  var clickableElementRects: [CGRect] {
      _clickableElementRectsRef.value
  }

  private var visualizationWindow: NSWindow
  private var visualizationView: RectDrawingView

  init() {
    visualizationWindow = NSWindow(
      contentRect: NSScreen.main!.frame,
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    visualizationWindow.level = .floating
    visualizationWindow.backgroundColor = NSColor.clear
    visualizationWindow.isOpaque = false
    visualizationWindow.hasShadow = false
    visualizationWindow.ignoresMouseEvents = true
    
    visualizationView = RectDrawingView(frame: visualizationWindow.contentView!.bounds)
    visualizationWindow.contentView = visualizationView
    visualizationWindow.makeKeyAndOrderFront(nil)
  }

  func redrawRects() {
    DispatchQueue.main.async {
      self.visualizationView.rects = self.clickableElementRects
      self.visualizationView.needsDisplay = true
    }
  }

  func getAttributeValue<T>(_ element: AXUIElement, attribute: String, value: inout T) -> AXError {
    var attributeValue: AnyObject?
    let res = AXUIElementCopyAttributeValue(element, attribute as CFString, &attributeValue)
    guard res == .success, let attributeValueUnwrapped = attributeValue else {
      return res
    }
    
    // Handle memory management properly
    if let cfValue = attributeValueUnwrapped as? Unmanaged<AnyObject> {
      value = cfValue.takeRetainedValue() as! T
    } else {
      value = attributeValueUnwrapped as! T
    }

    return res
  }

  func recursivelyGetAXChildren(element: AXUIElement) -> [AXUIElement] {
    var children: CFTypeRef?

    // Check if it has a visible children list.
    var attributes: CFArray?
    let res = AXUIElementCopyAttributeNames(element, &attributes)
    guard res == .success else {
      // print("Failed to get attributes: \(res)")
      return []
    }
    let attributeList = attributes as! [String]

    if attributeList.contains("AXVisibleChildren") {
      // Get the list of visible children.
      let res = AXUIElementCopyAttributeValue(element, kAXVisibleChildrenAttribute as CFString, &children)
      guard res == .success else {
        // print("Failed to get children: \(res)")
        return []
      }
    } else { 
      let res = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
      guard res == .success else {
        // print("Failed to get children attribute: \(res)")
        return []
      }
    }

    let childElements: [AXUIElement] = children as! [AXUIElement]

    return childElements + childElements.flatMap {
      recursivelyGetAXChildren(element: $0)
    }
  }
  
  let throttleTime: CFAbsoluteTime = 1.0
  var lastUpdateTime: CFAbsoluteTime = 0
  func update() {
    let now = CFAbsoluteTimeGetCurrent()
    if now - lastUpdateTime < throttleTime {
      return
    }
    lastUpdateTime = now

    Task {
      await getClickableElements()
    }
  }

  func getClickableElements() async {
  #if DEBUG
    let timeBefore = CFAbsoluteTimeGetCurrent()
  #endif

    // Get all UI elements from all apps
    let systemWideElement = AXUIElementCreateSystemWide()
    
    /*
    var app: AnyObject?
    let res = AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedApplicationAttribute as CFString, &app)
    guard res == .success else {
        print("Failed to get focused application attribute: \(res)")
        return
    }
    let appElement: AXUIElement = app as! AXUIElement
    */

    var appElement_: AXUIElement?
    let res = getAttributeValue(systemWideElement, attribute: kAXFocusedApplicationAttribute, value: &appElement_)
    if res != .success {
      // print("Failed to get focused application attribute: \(res)")
      return
    }
    guard let appElement = appElement_ else { return }
    
    // Get all UI elements that are visible on the screen (by all apps) AXApplication elements
    let appElements = recursivelyGetAXChildren(element: appElement)

    // Filter clickable elements
    let clickableElementRoles = ["AXButton", "AXRadioButton", "AXCheckBox",
      "AXSlider", "AXTabGroup", "AXTextField", "AXTextArea", "AXPopUpButton",
      "AXMenuButton", "AXApplication", "AXScrollBar", "AXMenuBar", "AXMenu",
      "AXMenuItem", "AXMenuBarItem", "AXGrowArea", "AXLink", "AXPopover",
      "AXHandle"]
    // let clickableElementActions = ["AXPress", "AXClick", "AXShowMenu", "AXDrag", "AXDrop"]
    // TODO: For drag events AXGrabbed attribute or those that respond to drag actions?

    // var newClickableElements: [AXUIElement] = []
    var newClickableElementRects: [CGRect] = []
    for element in appElements {
        var isClickable = false
        var attributeValue: AnyObject?
        // TODO: Profile if comparing actions is faster
        // let res = AXUIElementCopyAttributeValue(element,
        //     kAXActionsAttribute as CFString, &attributeValue)
        // if res == .success, let actions = attributeValue as? [String] {
        //   if actions.contains(where: { clickableElementActions.contains($0) }) {
        //     isClickable = true
        //   }
        // }
        // if !isClickable {
        let res = AXUIElementCopyAttributeValue(element,
          kAXRoleAttribute as CFString, &attributeValue)
        if res == .success, let role = attributeValue as? String {
          if clickableElementRoles.contains(role) {
            isClickable = true
          }
        }
        //}

        if isClickable {
          var sizeRef: AnyObject?
          let sizeRes = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
          var size = CGSize()
          let hasValidSize = sizeRes == .success &&
                            sizeRef != nil &&
                            AXValueGetValue(sizeRef as! AXValue, AXValueType.cgSize, &size)

          // Skip if too large
          if !hasValidSize || (size.width > maximumUIElementSize && size.height > maximumUIElementSize) {
            continue
          }

          // TODO: Check if rect are contained within the screen

          // Get position
          var positionRef: AnyObject?
          let posRes = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef)
          var position = CGPoint()
          let hasValidPosition = posRes == .success &&
                                positionRef != nil &&
                                AXValueGetValue(positionRef as! AXValue, AXValueType.cgPoint, &position)
          
          if hasValidPosition {
            let elementRect = CGRect(x: position.x, y: position.y, width: size.width, height: size.height)
            // newClickableElements.append(element)
            newClickableElementRects.append(elementRect)
          } else {
            continue
          }
        }
    }
    // clickableElements = newClickableElements
    // clickableElementRects = newClickableElementRects
    _clickableElementRectsRef.value = newClickableElementRects

  #if DEBUG
    let timeAfter = CFAbsoluteTimeGetCurrent()
    NSLog("Found \(newClickableElementRects.count) clickable elements in \(timeAfter - timeBefore) seconds")
    redrawRects()
  #endif
  }
}
