import XCTest
@testable import HongguoManjuMac

final class TextInputTests: XCTestCase {
    func testTextDeliveryUsesASCIIForShortLatinAndClipboardForCJKOrEmoji() {
        XCTAssertEqual(TextInputRouter.delivery(for: ""), .none)
        XCTAssertEqual(TextInputRouter.delivery(for: "\u{0000}\u{001B}"), .none)
        XCTAssertEqual(TextInputRouter.delivery(for: "hello 123"), .injectASCII("hello 123"))
        XCTAssertEqual(TextInputRouter.delivery(for: " "), .injectASCII(" "))
        XCTAssertEqual(TextInputRouter.delivery(for: "霸总"), .pasteClipboard("霸总"))
        XCTAssertEqual(TextInputRouter.delivery(for: "你好，世界！"), .pasteClipboard("你好，世界！"))
        XCTAssertEqual(TextInputRouter.delivery(for: "热播🔥"), .pasteClipboard("热播🔥"))
        XCTAssertEqual(TextInputRouter.delivery(for: "line1\r\nline2"), .pasteClipboard("line1\nline2"))
        let longASCII = String(repeating: "a", count: 301)
        XCTAssertEqual(TextInputRouter.delivery(for: longASCII), .pasteClipboard(longASCII))
    }

    func testEditorActiveDetectionFromRealAndroid14InputMethodDump() {
        // Real AOSP 14 dump with built-in LatinIME disabled and search EditText focused.
        let activeSearchBox = """
              mCurFocusedWindow=android.os.BinderProxy@94738b3 softInputMode=STATE_UNSPECIFIED|ADJUST_RESIZE
              mInputShown=false
                inputType=0x0 imeOptions=0x0 fieldId=0x0 fieldName=null actionId=0 actionLabel=null
                inputType=0x90001 imeOptions=0x10000003 privateImeOptions=null
              mServedInputConnection=RemoteInputConnectionImpl{connection=com.android.internal.inputmethod.EditableInputConnection@fbac129 finished=false mParentInputMethodManager.isActive()=true mServedView=android.widget.SearchView$SearchAutoComplete{a47725a}}
        """
        XCTAssertTrue(TextInputRouter.isEditorActive(in: activeSearchBox))

        // Real AOSP 14 dump on launcher / video feed with no EditText focused.
        let videoFeedNoEditor = """
              mCurFocusedWindow=android.os.BinderProxy@54425df softInputMode=STATE_UNSPECIFIED|ADJUST_NOTHING
              mInputShown=false
                inputType=0x0 imeOptions=0x0 fieldId=0x0 fieldName=null actionId=0 actionLabel=null
              mServedInputConnection=null
        """
        XCTAssertFalse(TextInputRouter.isEditorActive(in: videoFeedNoEditor))

        // Stale inputType lines must not report active when mServedInputConnection is null.
        let staleEditorWithNullConnection = """
              mCurFocusedWindow=android.os.BinderProxy@54425df
              mInputShown=false
                inputType=0x90001 imeOptions=0x10000003
              mServedInputConnection=null
        """
        XCTAssertFalse(TextInputRouter.isEditorActive(in: staleEditorWithNullConnection))

        let finishedConnection = """
              mCurFocusedWindow=android.os.BinderProxy@54425df
              mInputShown=false
                inputType=0x0
              mServedInputConnection=RemoteInputConnectionImpl{finished=true mParentInputMethodManager.isActive()=false}
        """
        XCTAssertFalse(TextInputRouter.isEditorActive(in: finishedConnection))

        let softKeyboardShown = "mInputShown=true"
        XCTAssertTrue(TextInputRouter.isEditorActive(in: softKeyboardShown))
    }

    func testDisplaySnapshotParsesCombinedWindowAndIMEDumpWithoutBreakingWindowState() {
        let combined = """
            mCurrentFocus=Window{abc u0 com.kylin.read/.SearchActivity}
            WindowStateAnimator{abc com.kylin.read/.SearchActivity}:
            mCurrentRotation=ROTATION_0
        ---HG-IME---
            mCurFocusedWindow=android.os.BinderProxy@94738b3
            mInputShown=false
            inputType=0x0
            inputType=0x90001
            mServedInputConnection=RemoteInputConnectionImpl{connection=EditableInputConnection finished=false mParentInputMethodManager.isActive()=true}
        """
        let snap = AndroidCLIAdapter.displaySnapshot(in: combined)
        XCTAssertEqual(snap.rotation, 0)
        XCTAssertEqual(snap.focus?.isHongguoForeground, true)
        XCTAssertEqual(snap.focus?.isRootHomeFeed, false)
        XCTAssertTrue(snap.isPlayerForeground)
        XCTAssertTrue(snap.isTextInputActive)
    }
}
