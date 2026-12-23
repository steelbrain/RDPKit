import CoreGraphics
import Foundation

/// A place on the server's desktop, in pixels from the primary monitor's top-left corner.
public struct RDPRemoteAppPoint: Equatable, Hashable, Sendable {
    public var x: Int32
    public var y: Int32

    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }

    static let zero = RDPRemoteAppPoint(x: 0, y: 0)

    static func + (left: Self, right: Self) -> Self {
        Self(
            x: Int32(clamping: Int64(left.x) + Int64(right.x)),
            y: Int32(clamping: Int64(left.y) + Int64(right.y))
        )
    }

    static func - (left: Self, right: Self) -> Self {
        Self(
            x: Int32(clamping: Int64(left.x) - Int64(right.x)),
            y: Int32(clamping: Int64(left.y) - Int64(right.y))
        )
    }
}

/// A size in the server's desktop pixels.
public struct RDPRemoteAppSize: Equatable, Hashable, Sendable {
    public var width: UInt32
    public var height: UInt32

    public init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }
}

/// A part of a RemoteApp window, in the server's desktop pixels. The right and bottom edges lie
/// just outside it.
public struct RDPRemoteAppRect: Equatable, Hashable, Sendable {
    public var left: Int32
    public var top: Int32
    public var right: Int32
    public var bottom: Int32

    public init(left: Int32, top: Int32, right: Int32, bottom: Int32) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }
}

/// One of a RemoteApp session's windows, as the server's window orders so far leave it
/// ([MS-RDPERP] 2.2.1.3.1), and ``RDPRemoteAppSession/moveWindow(_:to:size:isSnapped:)``. What the
/// server has not sent yet is at the value below, or nil.
public struct RDPRemoteAppWindow: Equatable, Identifiable, Sendable {
    public enum ShowState: Equatable, Sendable {
        case hidden
        case minimized
        case maximized
        /// Shown at its own size and place. A window of no width or height is nothing to show:
        /// Windows Server 2025 has two of its own in every session (observed live).
        case normal
    }

    /// Transparent strips outside the window's edges that still take the mouse, such as for
    /// resizing: send the input in them to the server.
    public struct ResizeMargins: Equatable, Sendable {
        public var left: UInt32
        public var top: UInt32
        public var right: UInt32
        public var bottom: UInt32

        public init(left: UInt32 = 0, top: UInt32 = 0, right: UInt32 = 0, bottom: UInt32 = 0) {
            self.left = left
            self.top = top
            self.right = right
            self.bottom = bottom
        }

        static let zero = ResizeMargins()
    }

    public enum Edge: UInt8, Sendable {
        case left = 0
        case top = 1
        case right = 2
        case bottom = 3
    }

    /// How far the window can be moved and resized on this device ([MS-RDPERP] 2.2.2.7.1).
    public struct SizeLimits: Equatable, Sendable {
        public var maximizedOrigin: RDPRemoteAppPoint
        public var maximizedSize: RDPRemoteAppSize
        public var minimumSize: RDPRemoteAppSize
        public var maximumSize: RDPRemoteAppSize

        public init(
            maximizedOrigin: RDPRemoteAppPoint,
            maximizedSize: RDPRemoteAppSize,
            minimumSize: RDPRemoteAppSize,
            maximumSize: RDPRemoteAppSize
        ) {
            self.maximizedOrigin = maximizedOrigin
            self.maximizedSize = maximizedSize
            self.minimumSize = minimumSize
            self.maximumSize = maximumSize
        }
    }

    /// The server's ID for the window, which ``RDPRemoteAppSession`` takes and
    /// `RDPGraphicsWindowMapping.windowID` names in Enhanced RemoteApp mode.
    public let id: UInt32
    /// The window this one belongs to, such as a dialog's; nil without one. It can name a window
    /// the client was not sent.
    public var ownerID: UInt32?
    /// The window's Win32 styles, such as WS_THICKFRAME, as far as the server says them: Windows
    /// Server 2025 leaves out WS_CAPTION and WS_VISIBLE (observed live).
    public var style: UInt32 = 0
    /// The window's Win32 extended styles, such as WS_EX_TOOLWINDOW.
    public var extendedStyle: UInt32 = 0
    public var showState = ShowState.hidden
    public var title = ""
    /// The window's top-left corner and size. The ``resizeMargins`` lie outside.
    public var origin = RDPRemoteAppPoint(x: 0, y: 0)
    public var size = RDPRemoteAppSize(width: 0, height: 0)
    public var resizeMargins = ResizeMargins()
    /// What a move has to add to the window's place instead of the ``resizeMargins``, once the answer
    /// to one has shown that. Every copy of the window has it, for the app's next move.
    var moveMargins: ResizeMargins?
    /// The part of the window that shows, in pixels from ``origin``: in a session without
    /// window-mapped graphics, what to cut out of the desktop's picture. It moves with the window
    /// until the server sends another.
    ///
    /// Servers count it from places of their own, which RDPKit evens out: xrdp from the window's
    /// corner, Weston from the desktop's.
    ///
    /// Of more than 256 rectangles, the one around them all takes their place.
    public var visibleRegion: [RDPRemoteAppRect] = []
    /// ClientOffset as the server sent it. In [MS-RDPERP] 2.2.1.3.1.2.1 it is the place of the
    /// window's client area on the desktop, but no server tested sends that, so place nothing by it.
    ///
    /// Windows sends ``origin`` plus ``clientAreaDelta``, which it does not count from the window
    /// either. Windows Server 2025 had 394,271 for a window at 200,120 whose client area was at
    /// 201,151 (observed live); the capture in 4.1.1.1 is alike. Weston and xrdp send 0,0.
    public var clientAreaOrigin = RDPRemoteAppPoint(x: 0, y: 0)
    /// Windows never sends it ([MS-RDPERP] note 3).
    public var clientAreaSize: RDPRemoteAppSize?
    /// WindowClientDelta as the server sent it. In [MS-RDPERP] it is the client area's top-left corner
    /// from the window's, but Windows counts it from the desktop's and, on Windows Server 2025, leaves
    /// out the left and top ``resizeMargins``: 194,151 for the window above, with margins of 7 and 0,
    /// where 1,31 was right. It has 0 for what would be negative. Weston and xrdp send 0,0.
    public var clientAreaDelta = RDPRemoteAppPoint(x: 0, y: 0)
    /// The top-level window this one is in. Windows never sends it ([MS-RDPERP] note 5).
    public var rootParentID: UInt32?
    /// Whether a render plug-in on this device draws the window. Windows never sends it
    /// ([MS-RDPERP] note 4).
    public var isDrawnByPlugIn = false
    /// Whether the window is to have a button in the taskbar, or a tab in its application's. Weston
    /// says no for a dialog; Windows Server 2025 says nothing, so it stays true for dialogs and
    /// menus as well, which had an ``ownerID`` (observed live).
    public var hasTaskbarButton = true
    /// Whether the window keeps the server's place among the others that say so: do not
    /// reorder them, or put another window between them.
    public var enforcesServerOrder = false
    /// Whether the window is a toolbar anchored to ``appBarEdge``; only with
    /// ``RDPRemoteAppFeatures/appBars``.
    public var isAppBar = false
    public var appBarEdge: Edge?
    /// The icon for title bars and taskbar buttons.
    public var smallIcon: RDPRemoteAppIcon?
    /// The icon for window switchers and the Dock.
    public var largeIcon: RDPRemoteAppIcon?
    /// A badge on the window's taskbar button, and the text describing it.
    public var overlayIcon: RDPRemoteAppIcon?
    public var overlayDescription = ""
    /// Whether the server hides the window though it stays open: keep it, but show it nowhere.
    /// Only with ``RDPRemoteAppFeatures/windowCloaking``.
    public var isCloaked = false
    /// The latest limits for moving and resizing; nil until the first move or resize starts.
    public var sizeLimits: SizeLimits?
    /// Windows with the same ID belong to one application; nil until the server answers
    /// ``RDPRemoteAppSession/requestApplicationID(ofWindow:)``.
    public var applicationID: String?
    /// The process that owns the window on the server and its image, from servers that send
    /// the extended answer.
    public var processID: UInt32?
    public var processImageName: String?

    public init(id: UInt32) {
        self.id = id
    }
}

/// A window or notification icon's picture, as premultiplied RGBA pixels. [MS-RDPERP] 2.2.1.2.3
/// combines a color bitmap and a 1-bpp mask, both with rows from the bottom padded to 4 bytes: a
/// 32-bpp picture brings its own alpha, and in any other the mask's 1 bits are transparent.
public struct RDPRemoteAppIcon: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    /// The rows from the top, 4 bytes a pixel: red, green, blue and alpha, with the colors
    /// premultiplied by alpha.
    public let pixels: Data

    init(width: Int, height: Int, pixels: Data) {
        self.width = width
        self.height = height
        bytesPerRow = width * 4
        self.pixels = pixels
    }

    /// The pixels as an sRGB `CGImage`, for `NSImage(cgImage:size:)` or `UIImage(cgImage:)`.
    public var cgImage: CGImage? {
        rdpPremultipliedRGBAImage(pixels, width: width, height: height)
    }
}

/// An icon a remote program shows in the notification area ([MS-RDPERP] 2.2.1.3.2).
public struct RDPRemoteAppNotificationIcon: Equatable, Identifiable, Sendable {
    /// The icon's own ID is only unique among its window's.
    public struct ID: Equatable, Hashable, Sendable {
        public var windowID: UInt32
        public var iconID: UInt32

        public init(windowID: UInt32, iconID: UInt32) {
            self.windowID = windowID
            self.iconID = iconID
        }
    }

    public let id: ID
    /// Which mouse and keyboard messages the program expects: 0 as on Windows NT 4.0, 3 as on
    /// Windows 2000, 4 as since Windows Vista.
    public var version: UInt32 = 0
    public var toolTip = ""
    public var isHidden = false
    public var icon: RDPRemoteAppIcon?

    public init(id: ID) {
        self.id = id
    }
}

/// A message a remote program shows at its notification icon ([MS-RDPERP] 2.2.1.3.2.2.3).
public struct RDPRemoteAppNotification: Equatable, Sendable {
    public enum Symbol: Equatable, Sendable {
        case none
        case information
        case warning
        case error
    }

    public var iconID: RDPRemoteAppNotificationIcon.ID
    /// Both empty when the program takes its message back.
    public var title: String
    public var text: String
    public var symbol: Symbol
    public var playsSound: Bool
    /// How long to show the message.
    public var timeoutMilliseconds: UInt32

    public init(
        iconID: RDPRemoteAppNotificationIcon.ID,
        title: String,
        text: String,
        symbol: Symbol = .none,
        playsSound: Bool = true,
        timeoutMilliseconds: UInt32
    ) {
        self.iconID = iconID
        self.title = title
        self.text = text
        self.symbol = symbol
        self.playsSound = playsSound
        self.timeoutMilliseconds = timeoutMilliseconds
    }
}

/// A move or resize of a window that the server hands to the client, or its end
/// ([MS-RDPERP] 2.2.2.7.2, 2.2.2.7.3).
public struct RDPRemoteAppMoveSize: Equatable, Sendable {
    public enum Kind: UInt16, Sendable {
        case left = 1
        case right = 2
        case top = 3
        case topLeft = 4
        case topRight = 5
        case bottom = 6
        case bottomLeft = 7
        case bottomRight = 8
        case move = 9
        case keyboardMove = 10
        case keyboardSize = 11
    }

    public var windowID: UInt32
    /// The edge or corner being dragged, or a move.
    public var kind: Kind
    /// At the start, where the mouse button went down, but for ``Kind/move`` the pointer's
    /// offset from the window's top-left corner. At the end, the window's top-left corner.
    public var position: RDPRemoteAppPoint

    public init(windowID: UInt32, kind: Kind, position: RDPRemoteAppPoint) {
        self.windowID = windowID
        self.kind = kind
        self.position = position
    }
}

/// What a RemoteApp session's server says of its windows, in the order it says it.
///
/// Windows and notification icons last as long as the connection: when `run` or `connect`
/// returns they are all gone, with no event for each. A Server Redirection within the call
/// deletes them, and the connection it leads to starts with none.
public enum RDPRemoteAppEvent: Equatable, Sendable {
    /// The server's answer to a launch, ``RDPConnectionConfiguration/remoteApp``'s included. After
    /// a failure of that one, the session ends with
    /// ``RDPConnectionFailure/remoteAppLaunch(result:)`` when there is no window or notification
    /// icon to see and the app has launched no other program, here at the latest. RDPKit tries it
    /// again itself after ``RDPRemoteAppLaunchCode/hookNotLoaded`` and
    /// ``RDPRemoteAppLaunchCode/sessionLocked``.
    case launchCompleted(RDPRemoteAppLaunchResult)
    /// A new window, or one listed again: Windows Server 2025 can delete all windows and create the
    /// same ones seconds later when a client joins its session (observed live).
    ///
    /// Where windows have pictures of their own (``RDPGraphicsFrameSnapshot/windowMapping``), the
    /// last one `onGraphicsFrame` got since the window was last deleted is its current picture. It
    /// can come before this event, so keep pictures of windows not created yet. If the window's
    /// last picture came before it was deleted, `onGraphicsFrame` gets that again right after this
    /// event, without a ``RDPGraphicsFrameSnapshot/frameID``, or at the end of the RDPGFX frame
    /// the event comes in.
    case windowCreated(RDPRemoteAppWindow)
    /// The window with everything it holds, whichever part changed.
    case windowUpdated(RDPRemoteAppWindow)
    /// The window is gone, and an app can drop its picture.
    case windowDeleted(id: UInt32)
    case notificationIconCreated(RDPRemoteAppNotificationIcon)
    case notificationIconUpdated(RDPRemoteAppNotificationIcon)
    case notificationIconDeleted(id: RDPRemoteAppNotificationIcon.ID)
    case notificationShown(RDPRemoteAppNotification)
    /// The server's windows from front to back. It can name windows the client was not sent.
    case windowOrderChanged([UInt32])
    /// The window to bring to the front and give the keyboard; nil when the active window is none
    /// of those created so far, so a window of this device's own keeps the keyboard. It can be a
    /// hidden one, such as Windows' "Rdptray", which leaves nothing to bring to the front.
    case activeWindowChanged(id: UInt32?)
    /// Whether the server watches the desktop the user is at. While it does not, such as at its
    /// logon screen or a User Account Control prompt, there are no windows, and only the
    /// desktop's picture shows what it waits for.
    case desktopMonitoringChanged(isMonitored: Bool)
    /// The server sends all its windows anew, up to ``synchronizationCompleted``. The ones
    /// before were just deleted.
    case synchronizationBegan
    case synchronizationCompleted
    /// Move or resize the window on this device, holding back the mouse and keyboard from the
    /// server until it is done; only with ``RDPRemoteAppFeatures/localMoveSize``.
    case moveSizeBegan(RDPRemoteAppMoveSize)
    /// The server's window is where ``RDPRemoteAppMoveSize/position`` says.
    case moveSizeEnded(RDPRemoteAppMoveSize)
    /// Whether a remote program, such as a video player, needs the display to stay on.
    case displayRequiredChanged(Bool)
    /// Whether the server's screen saver is enabled, not whether it is running.
    case screenSaverChanged(isEnabled: Bool)
    /// Whether the server's screen saver is set to lock the session.
    case screenSaverLockChanged(isEnabled: Bool)
}
