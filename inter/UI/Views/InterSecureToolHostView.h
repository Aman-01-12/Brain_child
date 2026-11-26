#import <Cocoa/Cocoa.h>

#import "InterInterviewToolTypes.h"

NS_ASSUME_NONNULL_BEGIN

@class InterSecureCodeEditorView;
@class InterSecureWhiteboardView;
@class InterSecureToolsBridge;

@interface InterSecureToolHostView : NSView

@property (nonatomic, assign, readonly) InterInterviewToolKind activeToolKind;
@property (nonatomic, strong, readonly) InterSecureCodeEditorView *codeEditorView;
@property (nonatomic, strong, readonly) InterSecureWhiteboardView *whiteboardView;

- (void)setActiveToolKind:(InterInterviewToolKind)toolKind;
- (void)activateActiveToolResponder;

/// CANDIDATE MODE (interviewer-controlled toggle). Adopt a session-owned tools
/// bridge instead of the host lazily creating/owning its own. A no-op (NSLog) if
/// a bridge has already been resolved (created or adopted) — a late call cannot
/// swap the bridge under a mounted tool.
- (void)adoptToolsBridge:(InterSecureToolsBridge *)bridge;

@end

NS_ASSUME_NONNULL_END
