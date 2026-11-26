#import "InterRemoteVideoLayoutManager.h"
#import "InterParticipantOverlayView.h"
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>

#if __has_include("inter-Swift.h")
#import "inter-Swift.h"
#endif

// ---------------------------------------------------------------------------
// Internal tile key helpers
// ---------------------------------------------------------------------------
static NSString *const kScreenShareTileKey = @"__screenshare__";
static NSString *const kLocalSelfTileKey   = @"__localself__";
static NSString *const kInterPreferGridLayoutKey = @"InterPreferGridLayout";

// ---------------------------------------------------------------------------
// InterRemoteVideoTileView — wrapper around InterRemoteVideoView that adds:
//   • Dark rounded rect background (filmstrip look)
//   • Participant name label at the bottom
//   • Hover highlight via NSTrackingArea
//   • Click-to-spotlight via target/action
// ---------------------------------------------------------------------------
@interface InterRemoteVideoTileView : NSView
@property (nonatomic, strong) NSView *videoView;
@property (nonatomic, strong) NSTextField *nameLabel;
@property (nonatomic, copy) NSString *tileKey;
@property (nonatomic, weak) id spotlightTarget;
@property (nonatomic, assign) SEL spotlightAction;
@property (nonatomic, assign) BOOL isHovered;
@property (nonatomic, assign) BOOL isSpeaking;
@property (nonatomic, strong) NSTrackingArea *hoverTrackingArea;
/// [Phase 8.2.3] Hand-raise badge (hand.raised SF Symbol, top-left corner).
@property (nonatomic, strong) InterTileBadge *handRaiseBadge;
@property (nonatomic, assign) BOOL handRaised;
/// Mic-muted badge (mic.slash SF Symbol, bottom-right corner), shown when isMicMuted=YES.
/// Updated by the setIsMicMuted: custom setter — driven by LiveKit track events.
@property (nonatomic, strong) InterTileBadge *micMutedBadge;
/// Three-dot moderation menu button shown at top-right on hover (host mode only).
@property (nonatomic, strong) NSButton *moderationMenuButton;
/// When YES, the moderation menu button is shown on hover.
@property (nonatomic, assign) BOOL showsModerationMenu;
/// Whether this participant's microphone is currently muted (updated by track events).
/// Drives the visual mic indicator on the tile.
@property (nonatomic, assign) BOOL isMicMuted;
/// Whether the HOST has explicitly muted this participant (via tile action or Mute All).
/// Drives the tile three-dot menu label ("Mute Mic" vs "Unmute Mic"),
/// independent of the participant's self-mute state.
@property (nonatomic, assign) BOOL isHostMuted;
/// Room-wide: whether a global Mute-All is active. Fed into the cause-derived menu
/// (InterModerationTileState.deriveMic) so the mic action reflects mute-all correctly.
@property (nonatomic, assign) BOOL globalMuteActive;
/// Room-wide: whether a global camera Lock-All is active. Fed into the cause-derived camera
/// menu (deriveCamera) so the camera action reflects lock-all (PR #2). Distinct from the
/// per-tile isHostCameraLocked, exactly as globalMuteActive is distinct from isHostMuted.
@property (nonatomic, assign) BOOL globalCameraLockActive;
/// Room-wide: whether this is an interview room. In interview mode the host may
/// force-activate, so the primary action reads a direct "Unmute".
@property (nonatomic, assign) BOOL interviewMode;
/// Host-only glanceable caption showing WHY this participant is muted (self / by-host /
/// mute-all), derived from the same cause as the menu action (InterModerationTileState).
/// Always visible (no menu open needed); hidden for non-hosts, the host's own tile, and
/// when the mic is live. Updated by -updateMicCaption.
@property (nonatomic, strong) NSTextField *micCaptionLabel;
/// Host-only glanceable caption showing WHY this participant's camera is off (self /
/// locked-by-host / lock-all), the camera mirror of micCaptionLabel (PR #2). Stacked just
/// above the mic caption. Hidden for non-hosts, the host's own tile, and when camera is on.
@property (nonatomic, strong) NSTextField *camCaptionLabel;
/// Whether this participant's camera is currently muted (updated by track events).
@property (nonatomic, assign) BOOL isCameraMuted;
/// When YES this tile is the current host-forced spotlight. The three-dot menu
/// shows "Unpin for All" instead of "Pin for All".
@property (nonatomic, assign) BOOL isPinnedByHost;
/// When YES all 5 host-pin slots are taken and this tile is not pinned;
/// the tile menu should show a disabled "Pin for All" item.
@property (nonatomic, assign) BOOL allPinSlotsUsed;
/// Called when the host selects an action from the tile's moderation menu.
@property (nonatomic, copy, nullable) void (^moderationMenuHandler)(NSString *tileKey, NSString *action);
/// Co-host crown badge (crown SF Symbol, top-right corner), shown when isCoHost=YES.
@property (nonatomic, strong) InterTileBadge *coHostBadge;
@property (nonatomic, assign) BOOL isCoHost;
/// Host-camera-locked badge (lock SF Symbol), shown when the host has locked this participant's camera.
@property (nonatomic, strong) InterTileBadge *cameraLockedBadge;
@property (nonatomic, assign) BOOL isHostCameraLocked;
/// CANDIDATE MODE (interviewer-controlled toggle): persistent unlocked badge (lock.open
/// SF Symbol), shown while the server reports this candidate as being in normal mode.
@property (nonatomic, strong) InterTileBadge *candidateModeBadge;
@property (nonatomic, assign) BOOL candidateNormalMode;
/// When YES, this tile belongs to the meeting host. The moderation menu shows only pin/unpin.
@property (nonatomic, assign) BOOL isHostParticipant;
/// When YES, the local user is the meeting host and may assign or revoke co-host status.
/// When NO (local user is a co-host), the Make/Remove Co-Host menu items are hidden.
@property (nonatomic, assign) BOOL localUserCanAssignCoHost;
/// Avatar placeholder shown when the participant's camera is off (no video).
/// A circular badge with the participant's initial, centered in the tile.
@property (nonatomic, strong) NSView *avatarPlaceholder;
/// The initial-letter label inside the avatar placeholder circle.
@property (nonatomic, strong) NSTextField *avatarInitial;
/// Diagonal stage-surface gradient backing the tile (shown behind video / around the
/// camera-off avatar). Matches the design catalogue's tile background (DESIGN-SPEC §7.5).
@property (nonatomic, strong) CAGradientLayer *tileGradient;
/// Bottom name scrim — a black→transparent gradient (`from-black/80 to-transparent`) that
/// keeps the name legible over bright video. A layer-hosting view above the video/avatar
/// and below the name label and badges.
@property (nonatomic, strong) NSView *nameScrim;
/// When YES, the avatar placeholder is shown and the video view is hidden
/// (participant present but camera off). Driven by presence + track/frame events.
@property (nonatomic, assign) BOOL cameraOff;

/// Update the avatar's initial letter when the display name becomes known.
- (void)updateAvatarInitialFromDisplayName:(NSString *)displayName;
/// Compute the single-character avatar initial for a display name.
+ (NSString *)initialForDisplayName:(NSString *)displayName;
@end

@implementation InterRemoteVideoTileView

- (instancetype)initWithVideoView:(NSView *)videoView
                          tileKey:(NSString *)tileKey
                      displayName:(NSString *)displayName {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;

    self.wantsLayer = YES;
    self.layer.backgroundColor = [InterDesignTokens tileGradientBottom].CGColor;
    self.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
    self.layer.masksToBounds = YES;

    // Diagonal stage-surface gradient (neutral-800 → neutral-900, top-left → bottom-right),
    // matching the catalogue tile background. Sits below the video/avatar/name subviews;
    // shows behind a camera-off avatar and as letterbox fill. Resized in -layout.
    self.tileGradient = [CAGradientLayer layer];
    self.tileGradient.colors = @[ (__bridge id)[InterDesignTokens tileGradientTop].CGColor,
                                  (__bridge id)[InterDesignTokens tileGradientBottom].CGColor ];
    self.tileGradient.startPoint = CGPointMake(0.0, 1.0); // top-left
    self.tileGradient.endPoint   = CGPointMake(1.0, 0.0); // bottom-right
    [self.layer insertSublayer:self.tileGradient atIndex:0];

    self.tileKey = tileKey;
    self.videoView = videoView;
    videoView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self addSubview:videoView];

    // Avatar placeholder — shown when the participant's camera is off. Sits above
    // the video view but below the name label / badges. A circular grey badge with
    // the participant's initial, centred in the tile (standard video-call style).
    NSView *avatar = [[NSView alloc] initWithFrame:NSZeroRect];
    avatar.wantsLayer = YES;
    avatar.layer.backgroundColor = [InterDesignTokens avatarFill].CGColor;
    avatar.hidden = YES;
    [self addSubview:avatar];
    self.avatarPlaceholder = avatar;

    NSTextField *initial = [NSTextField labelWithString:[[self class] initialForDisplayName:displayName]];
    initial.font = [NSFont systemFontOfSize:32 weight:NSFontWeightSemibold];
    initial.textColor = [NSColor whiteColor];
    initial.alignment = NSTextAlignmentCenter;
    initial.backgroundColor = [NSColor clearColor];
    initial.drawsBackground = NO;
    [avatar addSubview:initial];
    self.avatarInitial = initial;

    // Bottom name scrim — black→transparent gradient (from-black/80 to-transparent),
    // above the video/avatar but below the name label, so names stay legible over
    // bright video. Frame set in -layout. (DESIGN-SPEC §7.5 "name over scrim".)
    self.nameScrim = [[NSView alloc] initWithFrame:NSZeroRect];
    CAGradientLayer *scrimLayer = [CAGradientLayer layer];
    scrimLayer.colors = @[ (__bridge id)[InterDesignTokens nameScrim].CGColor,
                           (__bridge id)[NSColor clearColor].CGColor ];
    scrimLayer.startPoint = CGPointMake(0.5, 0.0); // bottom (solid)
    scrimLayer.endPoint   = CGPointMake(0.5, 1.0); // top (transparent)
    self.nameScrim.layer = scrimLayer;
    self.nameScrim.wantsLayer = YES;
    [self addSubview:self.nameScrim];

    // Name label pinned to bottom
    self.nameLabel = [NSTextField labelWithString:displayName];
    self.nameLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    self.nameLabel.textColor = [NSColor whiteColor];
    self.nameLabel.backgroundColor = [NSColor clearColor];
    self.nameLabel.drawsBackground = NO;
    self.nameLabel.alignment = NSTextAlignmentCenter;
    self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.nameLabel.maximumNumberOfLines = 1;
    [self addSubview:self.nameLabel];

    // Host-only mic cause caption — a small dark chip just above the name showing
    // "Self-muted" / "Muted by you" / "Muted (mute-all)". Driven by -updateMicCaption
    // from the SAME deriveMic cause as the menu action, so caption and menu never
    // disagree. Self-sizing pill; frame computed in -layout. Hidden by default.
    self.micCaptionLabel = [NSTextField labelWithString:@""];
    self.micCaptionLabel.font = [NSFont systemFontOfSize:9 weight:NSFontWeightSemibold];
    self.micCaptionLabel.textColor = [NSColor whiteColor];
    self.micCaptionLabel.alignment = NSTextAlignmentCenter;
    self.micCaptionLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.micCaptionLabel.maximumNumberOfLines = 1;
    self.micCaptionLabel.drawsBackground = NO;
    self.micCaptionLabel.wantsLayer = YES;
    self.micCaptionLabel.layer.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.6].CGColor;
    self.micCaptionLabel.layer.cornerRadius = [InterDesignTokens callChromeCornerRadius];
    self.micCaptionLabel.hidden = YES;
    [self addSubview:self.micCaptionLabel];

    // Host-only camera cause caption — mirror of micCaptionLabel (PR #2), stacked just
    // above it. Shows "Camera off" / "Locked by you" / "Locked (lock-all)" from the same
    // deriveCamera cause as the camera menu action. Hidden by default.
    self.camCaptionLabel = [NSTextField labelWithString:@""];
    self.camCaptionLabel.font = [NSFont systemFontOfSize:9 weight:NSFontWeightSemibold];
    self.camCaptionLabel.textColor = [NSColor whiteColor];
    self.camCaptionLabel.alignment = NSTextAlignmentCenter;
    self.camCaptionLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.camCaptionLabel.maximumNumberOfLines = 1;
    self.camCaptionLabel.drawsBackground = NO;
    self.camCaptionLabel.wantsLayer = YES;
    self.camCaptionLabel.layer.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.6].CGColor;
    self.camCaptionLabel.layer.cornerRadius = [InterDesignTokens callChromeCornerRadius];
    self.camCaptionLabel.hidden = YES;
    [self addSubview:self.camCaptionLabel];

    // Mic-muted indicator — bottom-right corner, shown when the participant's
    // microphone track is muted. Secondary indicator; does not affect host
    // controls (the three-dot menu label uses isHostMuted exclusively).
    self.micMutedBadge = [[InterTileBadge alloc] initWithSymbolName:[InterDesignTokens symbolMicMuted]
                                                               tint:[InterDesignTokens accentDanger]];
    self.micMutedBadge.hidden = YES;
    [self addSubview:self.micMutedBadge];

    // Moderation three-dot button — top-right corner, visible on hover in host mode
    self.moderationMenuButton = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 22, 22)];
    self.moderationMenuButton.title = @"";
    NSImageSymbolConfiguration *menuCfg =
        [NSImageSymbolConfiguration configurationWithPointSize:[InterDesignTokens badgeSymbolPointSize]
                                                        weight:NSFontWeightSemibold];
    self.moderationMenuButton.image =
        [[NSImage imageWithSystemSymbolName:[InterDesignTokens symbolModerationMenu]
                   accessibilityDescription:@"Moderation menu"]
            imageWithSymbolConfiguration:menuCfg];
    self.moderationMenuButton.imagePosition = NSImageOnly;
    self.moderationMenuButton.bezelStyle = NSBezelStyleRounded;
    self.moderationMenuButton.bordered = NO;
    [self.moderationMenuButton setWantsLayer:YES];
    self.moderationMenuButton.layer.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.65].CGColor;
    self.moderationMenuButton.layer.cornerRadius = [InterDesignTokens callChromeCornerRadius];
    self.moderationMenuButton.contentTintColor = [NSColor whiteColor];
    [self.moderationMenuButton setTarget:self];
    [self.moderationMenuButton setAction:@selector(showModerationMenu:)];
    self.moderationMenuButton.hidden = YES;
    [self addSubview:self.moderationMenuButton];

    // Co-host crown badge — SF Symbol via shared design tokens (spec §6.3)
    self.coHostBadge = [[InterTileBadge alloc] initWithSymbolName:[InterDesignTokens symbolCoHost]
                                                             tint:[InterDesignTokens accentGold]];
    self.coHostBadge.hidden = YES;
    [self addSubview:self.coHostBadge];

    // Host-camera-locked badge — SF Symbol via shared design tokens (spec §6.3)
    self.cameraLockedBadge = [[InterTileBadge alloc] initWithSymbolName:[InterDesignTokens symbolCameraLocked]
                                                                   tint:[InterDesignTokens badgeForeground]];
    self.cameraLockedBadge.hidden = YES;
    [self addSubview:self.cameraLockedBadge];

    // CANDIDATE MODE (interviewer-controlled toggle): persistent unlocked badge,
    // top-left next to the hand-raise badge.
    self.candidateModeBadge = [[InterTileBadge alloc] initWithSymbolName:[InterDesignTokens symbolCandidateNormalMode]
                                                                     tint:[InterDesignTokens accentGold]];
    self.candidateModeBadge.hidden = YES;
    self.candidateModeBadge.toolTip = @"Normal mode: Secure Interview restrictions are lifted";
    [self addSubview:self.candidateModeBadge];

    return self;
}

/// Fade a badge in/out instead of flipping `hidden` instantly (spec §6.3 motion).
- (void)setBadge:(NSView *)badge visible:(BOOL)visible {
    if (visible) {
        badge.hidden = NO;
        badge.alphaValue = 0.0;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.15;
            badge.animator.alphaValue = 1.0;
        } completionHandler:nil];
    } else {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.15;
            badge.animator.alphaValue = 0.0;
        } completionHandler:^{
            // Guard against a re-show that started during this fade-out.
            if (badge.alphaValue == 0.0) { badge.hidden = YES; }
        }];
    }
}

- (void)setHandRaised:(BOOL)handRaised {
    _handRaised = handRaised;
    [self setBadge:self.handRaiseBadge visible:handRaised];
}

/// Custom setter: propagate mic-muted state to the visual badge immediately.
/// Without this, isMicMuted is set but the badge never appears (no drawRect
/// trigger for layer-backed views). This is the Bug 3 host-tile fix.
- (void)setIsMicMuted:(BOOL)isMicMuted {
    if (_isMicMuted == isMicMuted) return;
    _isMicMuted = isMicMuted;
    [self setBadge:self.micMutedBadge visible:isMicMuted];
    [self updateMicCaption];
}

// The mic caption + the menu action are both pure functions of (isMicMuted, isHostMuted,
// globalMuteActive) via InterModerationTileState.deriveMic, so any change to those inputs
// — or to whether this tile is host-moderatable — must recompute the caption.
- (void)setIsHostMuted:(BOOL)isHostMuted {
    if (_isHostMuted == isHostMuted) return;
    _isHostMuted = isHostMuted;
    [self updateMicCaption];
}

- (void)setGlobalMuteActive:(BOOL)globalMuteActive {
    if (_globalMuteActive == globalMuteActive) return;
    _globalMuteActive = globalMuteActive;
    [self updateMicCaption];
}

- (void)setShowsModerationMenu:(BOOL)showsModerationMenu {
    if (_showsModerationMenu == showsModerationMenu) return;
    _showsModerationMenu = showsModerationMenu;
    [self updateMicCaption];
    [self updateCamCaption];
}

- (void)setIsHostParticipant:(BOOL)isHostParticipant {
    if (_isHostParticipant == isHostParticipant) return;
    _isHostParticipant = isHostParticipant;
    [self updateMicCaption];
    [self updateCamCaption];
}

/// Recompute the host-only mic cause caption from deriveMic. Shown only to hosts
/// (showsModerationMenu) for moderatable tiles (not the host's own tile) and only when
/// the mic is actually muted — a live mic gets no caption (no clutter on normal state).
- (void)updateMicCaption {
    BOOL eligible = self.showsModerationMenu && !self.isHostParticipant;
    if (!eligible) {
        if (!self.micCaptionLabel.hidden) { self.micCaptionLabel.hidden = YES; [self setNeedsLayout:YES]; }
        return;
    }
    InterMicTileState *st =
        [InterModerationTileState deriveMicWithReallyMuted:self.isMicMuted
                                              hostBlocked:self.isHostMuted
                                               globalMute:self.globalMuteActive
                                        pendingSelfAction:NO
                                               askPending:NO
                                          isInterviewMode:self.interviewMode];
    if (st.cause == InterMicCauseMicOn) {
        if (!self.micCaptionLabel.hidden) { self.micCaptionLabel.hidden = YES; [self setNeedsLayout:YES]; }
        return;
    }
    self.micCaptionLabel.stringValue = st.captionText;
    self.micCaptionLabel.hidden = NO;
    [self setNeedsLayout:YES];
}

// The camera caption + camera menu action are both pure functions of (cameraOff,
// isHostCameraLocked, globalCameraLockActive) via deriveCamera (PR #2), so any change to
// those inputs recomputes the caption.
- (void)setGlobalCameraLockActive:(BOOL)globalCameraLockActive {
    if (_globalCameraLockActive == globalCameraLockActive) return;
    _globalCameraLockActive = globalCameraLockActive;
    [self updateCamCaption];
}

/// Recompute the host-only camera cause caption from deriveCamera. Shown only to hosts
/// for moderatable tiles, and only when the camera is actually off — a live camera gets
/// no caption. Mirrors -updateMicCaption.
- (void)updateCamCaption {
    BOOL eligible = self.showsModerationMenu && !self.isHostParticipant;
    if (!eligible) {
        if (!self.camCaptionLabel.hidden) { self.camCaptionLabel.hidden = YES; [self setNeedsLayout:YES]; }
        return;
    }
    InterCamTileState *st =
        [InterModerationTileState deriveCameraWithCameraReallyOff:self.cameraOff
                                                       hostLocked:self.isHostCameraLocked
                                                       globalLock:self.globalCameraLockActive
                                                pendingSelfAction:NO
                                                       askPending:NO
                                                  isInterviewMode:self.interviewMode];
    if (st.cause == InterCamCauseCamOn) {
        if (!self.camCaptionLabel.hidden) { self.camCaptionLabel.hidden = YES; [self setNeedsLayout:YES]; }
        return;
    }
    self.camCaptionLabel.stringValue = st.captionText;
    self.camCaptionLabel.hidden = NO;
    [self setNeedsLayout:YES];
}

- (void)setIsCoHost:(BOOL)isCoHost {
    if (_isCoHost == isCoHost) return;
    _isCoHost = isCoHost;
    [self setBadge:self.coHostBadge visible:isCoHost];
}

- (void)setIsHostCameraLocked:(BOOL)isHostCameraLocked {
    if (_isHostCameraLocked == isHostCameraLocked) return;
    _isHostCameraLocked = isHostCameraLocked;
    [self setBadge:self.cameraLockedBadge visible:isHostCameraLocked];
    [self updateCamCaption];
}

- (void)setCandidateNormalMode:(BOOL)candidateNormalMode {
    if (_candidateNormalMode == candidateNormalMode) return;
    _candidateNormalMode = candidateNormalMode;
    [self setBadge:self.candidateModeBadge visible:candidateNormalMode];
}

/// Show/hide the avatar placeholder. When YES, the video view is hidden and the
/// circular initial badge is shown (participant present but camera off).
- (void)setCameraOff:(BOOL)cameraOff {
    if (_cameraOff == cameraOff) return;
    _cameraOff = cameraOff;
    // cameraOff is the participant's REAL camera state — recompute the host cause caption.
    [self updateCamCaption];

    if (!cameraOff) {
        // Revealing video: prepare the display layer for new frames first.
        // Rapid mute/unmute cycles can leave AVSampleBufferDisplayLayer in .failed
        // state; prepareForResume clears it so the first incoming frame is not dropped.
        if ([self.videoView respondsToSelector:@selector(prepareForResume)]) {
            [(id)self.videoView prepareForResume];
        }
    } else {
        // Going to camera-off: flush the last decoded frame out of the display layer.
        // This is the SINGLE place that clears the frozen frame — so even if a layout
        // pass momentarily shows the video view, there is nothing to draw but black
        // behind the avatar. Without this, the retained last frame shows around the
        // avatar circle (the "avatar floating over frozen video" glitch).
        if ([self.videoView respondsToSelector:@selector(shutdownRendering)]) {
            [(id)self.videoView shutdownRendering];
        }
    }

    // Swap avatar and video in a single composite pass so there is never a
    // frame where both are visible or both are hidden.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.avatarPlaceholder.hidden = !cameraOff;
    self.videoView.hidden = cameraOff;
    [CATransaction commit];
}

/// Update the avatar's initial letter when the display name becomes known.
- (void)updateAvatarInitialFromDisplayName:(NSString *)displayName {
    self.avatarInitial.stringValue = [[self class] initialForDisplayName:displayName];
}

/// Compute the single-character avatar initial for a display name.
+ (NSString *)initialForDisplayName:(NSString *)displayName {
    NSString *trimmed = [displayName stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return @"?";
    return [[trimmed substringToIndex:1] uppercaseString];
}

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    // Stage-surface gradient fills the tile; name scrim sits in the bottom band.
    // (No implicit animation during live resize.)
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.tileGradient.frame = b;
    self.nameScrim.frame = NSMakeRect(0, 0, b.size.width, [InterDesignTokens nameScrimHeight]);
    [CATransaction commit];
    // Video fills entire tile
    self.videoView.frame = b;
    // Avatar placeholder: centred circle sized to ~35% of the smaller dimension.
    CGFloat avatarD = MIN(b.size.width, b.size.height) * 0.35;
    avatarD = MAX(40.0, MIN(avatarD, 120.0));
    self.avatarPlaceholder.frame = NSMakeRect((b.size.width - avatarD) / 2.0,
                                              (b.size.height - avatarD) / 2.0,
                                              avatarD, avatarD);
    self.avatarPlaceholder.layer.cornerRadius = avatarD / 2.0;
    // Centre the initial label vertically within the circle.
    CGFloat initialH = avatarD * 0.5;
    self.avatarInitial.font = [NSFont systemFontOfSize:avatarD * 0.4 weight:NSFontWeightSemibold];
    self.avatarInitial.frame = NSMakeRect(0, (avatarD - initialH) / 2.0, avatarD, initialH);
    // Name label at bottom, 22px tall
    CGFloat labelH = 22.0;
    self.nameLabel.frame = NSMakeRect(0, 0, b.size.width, labelH);
    // Host-only mic cause caption: self-sizing dark chip centred just above the name,
    // kept clear of the bottom-right mic/camera badges.
    if (!self.micCaptionLabel.hidden) {
        CGFloat capW = MIN(self.micCaptionLabel.intrinsicContentSize.width + 12.0, b.size.width - 12.0);
        capW = MAX(capW, 0.0);
        self.micCaptionLabel.frame = NSMakeRect((b.size.width - capW) / 2.0, labelH + 3.0, capW, 15.0);
    }
    // Host-only camera cause caption: stacked just above the mic caption (or in its place
    // when the mic caption is hidden), so the two never overlap.
    if (!self.camCaptionLabel.hidden) {
        CGFloat camCapW = MIN(self.camCaptionLabel.intrinsicContentSize.width + 12.0, b.size.width - 12.0);
        camCapW = MAX(camCapW, 0.0);
        CGFloat camCapY = self.micCaptionLabel.hidden ? (labelH + 3.0) : (labelH + 3.0 + 17.0);
        self.camCaptionLabel.frame = NSMakeRect((b.size.width - camCapW) / 2.0, camCapY, camCapW, 15.0);
    }
    // Hand raise badge at top-left
    self.handRaiseBadge.frame = NSMakeRect(4, b.size.height - 28, 24, 24);
    // CANDIDATE MODE normal-mode badge, top-left next to the hand-raise badge.
    self.candidateModeBadge.frame = NSMakeRect(30, b.size.height - 28, 24, 24);
    // Mic-muted badge at bottom-right, just above the name label
    self.micMutedBadge.frame = NSMakeRect(b.size.width - 26, labelH + 2, 22, 22);
    // Co-host crown badge: top-right, below the moderation menu button
    self.coHostBadge.frame = NSMakeRect(b.size.width - 26, b.size.height - 54, 22, 22);
    // Host-camera-locked badge: bottom-right, left of the mic-muted badge
    self.cameraLockedBadge.frame = NSMakeRect(b.size.width - 52, labelH + 2, 22, 22);
    // Moderation menu button at top-right (symmetric with hand-raise badge)
    self.moderationMenuButton.frame = NSMakeRect(b.size.width - 26, b.size.height - 28, 22, 22);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverTrackingArea) {
        [self removeTrackingArea:self.hoverTrackingArea];
    }
    self.hoverTrackingArea = [[NSTrackingArea alloc]
                              initWithRect:self.bounds
                              options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp)
                              owner:self
                              userInfo:nil];
    [self addTrackingArea:self.hoverTrackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    self.isHovered = YES;
    if (!self.isSpeaking) {
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.5].CGColor;
        self.layer.borderWidth = 2.0;
    }
    if (self.showsModerationMenu) {
        self.moderationMenuButton.hidden = NO;
    }
}

- (void)mouseExited:(NSEvent *)event {
    self.isHovered = NO;
    if (!self.isSpeaking) {
        self.layer.borderColor = nil;
        self.layer.borderWidth = 0.0;
    }
    self.moderationMenuButton.hidden = YES;
}

- (void)setIsSpeaking:(BOOL)isSpeaking {
    _isSpeaking = isSpeaking;
    if (isSpeaking) {
        self.layer.borderColor = [NSColor systemGreenColor].CGColor;
        self.layer.borderWidth = 3.0;
    } else if (self.isHovered) {
        self.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.5].CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        self.layer.borderColor = nil;
        self.layer.borderWidth = 0.0;
    }
}

- (void)mouseDown:(NSEvent *)event {
    // Toggle: click filmstrip tile → promote to spotlight
    if (self.spotlightTarget && self.spotlightAction) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [self.spotlightTarget performSelector:self.spotlightAction withObject:self.tileKey];
#pragma clang diagnostic pop
    }
}

// Show pointer cursor on hover
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:[NSCursor pointingHandCursor]];
}

// ---------------------------------------------------------------------------
// Moderation menu
// ---------------------------------------------------------------------------

- (void)showModerationMenu:(NSButton *)sender {
    NSString *tileKey = self.tileKey;

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;

    // Helper to create a menu item that carries (tileKey, action) payload
    void (^addItem)(NSString *, NSString *) = ^(NSString *title, NSString *action) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(moderationMenuItemClicked:)
                                               keyEquivalent:@""];
        item.target = self;
        item.enabled = YES;
        item.representedObject = @{@"tileKey": tileKey, @"action": action};
        [menu addItem:item];
    };

    // When the tile belongs to the meeting host, co-hosts can only pin/unpin.
    // All other moderation actions (mute, camera, remove, role changes) are not
    // shown to avoid confusing no-op items in the menu.
    if (self.isHostParticipant) {
        if (self.isPinnedByHost) {
            addItem(@"Unpin for All", @"unpinForAll");
        } else if (self.allPinSlotsUsed) {
            NSMenuItem *limitItem = [[NSMenuItem alloc] initWithTitle:@"Pin for All (max 5 reached)"
                                                               action:nil
                                                        keyEquivalent:@""];
            limitItem.enabled = NO;
            [menu addItem:limitItem];
        } else {
            addItem(@"Pin for All", @"pinForAll");
        }
        NSPoint hostOrigin = NSMakePoint(NSMinX(sender.frame), NSMinY(sender.frame));
        [menu popUpMenuPositioningItem:nil atLocation:hostOrigin inView:self];
        return;
    }

    // Mic — single cause-derived action (+ optional secondary). The caption and the
    // action come from ONE cause (InterModerationTileState.deriveMic), so a "Mute"
    // action can never sit beside a "muted" state. isMicMuted = the participant's REAL
    // LiveKit state; isHostMuted = the host's per-tile block intent.
    //
    // TODO [Increment 2 — micPendingSelfAction]: pendingSelfAction/askPending are hard-coded
    // NO here (and in -updateMicCaption). To light up the "Off — can unmute" / "Asked to
    // unmute" captions (spec §3, Finding A), add a per-tile BOOL (e.g. tile.micAskPending)
    // that AppDelegate sets when it sends askToUnmute / removeMute against an off mic
    // (see handleTileModerationAction:), and clears when isMicMuted flips to NO or on
    // re-block / Mute-All. Then pass it here as pendingSelfAction: and askPending:.
    InterMicTileState *micState =
        [InterModerationTileState deriveMicWithReallyMuted:self.isMicMuted
                                              hostBlocked:self.isHostMuted
                                               globalMute:self.globalMuteActive
                                        pendingSelfAction:NO
                                               askPending:NO
                                          isInterviewMode:self.interviewMode];
    NSString *micActionKey;
    switch (micState.primaryAction) {
        case InterMicPrimaryActionMute:             micActionKey = @"muteMic";          break;
        case InterMicPrimaryActionAskToUnmute:      micActionKey = @"askToUnmute";      break;
        case InterMicPrimaryActionRemoveMute:      micActionKey = @"removeMute";       break;
        case InterMicPrimaryActionAllowToSpeak:     micActionKey = @"allowToSpeak";     break;
    }
    addItem(micState.primaryActionTitle, micActionKey);
    if (micState.secondaryAction == InterMicSecondaryActionBlockMic) {
        // Enforce-block someone already (self/globally) muted, so they cannot self-unmute.
        addItem(micState.secondaryActionTitle, @"blockMic");
    }

    // Camera — single cause-derived action (+ optional secondary), mirror of mic (PR #2).
    // cameraOff = the participant's REAL camera state (roster snapshot); isHostCameraLocked
    // = the host's per-tile lock intent; globalCameraLockActive = a room-wide Lock-All.
    // So "Stop Video" only ever appears when the camera is actually on, never beside a
    // locked/off caption.
    //
    // TODO [migration — camPendingSelfAction caption; UI-coupled]: pendingSelfAction/askPending
    // are hard-coded NO (here and in -updateCamCaption). To light up the "Off — can turn on" /
    // "Asked to turn on" captions (the camera twin of the mic micPendingSelfAction), add a
    // per-tile BOOL (e.g. tile.camAskPending) that AppDelegate sets when it sends
    // askToTurnOnCamera / removeCameraLock against an off camera, and clears when cameraOff
    // flips to NO or on re-lock / Lock-All. Then pass it here as pendingSelfAction: /
    // askPending:. Mirror of the mic TODO above; do both in the UI redesign.
    InterCamTileState *camState =
        [InterModerationTileState deriveCameraWithCameraReallyOff:self.cameraOff
                                                       hostLocked:self.isHostCameraLocked
                                                       globalLock:self.globalCameraLockActive
                                                pendingSelfAction:NO
                                                       askPending:NO
                                                  isInterviewMode:self.interviewMode];
    NSString *camActionKey;
    switch (camState.primaryAction) {
        case InterCamPrimaryActionStopVideo:   camActionKey = @"stopCamera";  break;
        case InterCamPrimaryActionAskToTurnOn: camActionKey = @"askToTurnOnCamera"; break;
        case InterCamPrimaryActionRemoveLock:  camActionKey = @"removeCameraLock"; break;
        case InterCamPrimaryActionAllowCamera: camActionKey = @"allowCamera"; break;
    }
    addItem(camState.primaryActionTitle, camActionKey);
    if (camState.secondaryAction == InterCamSecondaryActionLockCamera) {
        // Enforce-lock a camera already (self/globally) off, so they cannot self-enable.
        addItem(camState.secondaryActionTitle, @"lockCamera");
    }
    [menu addItem:[NSMenuItem separatorItem]];
    // Pin/Unpin toggles.
    if (self.isPinnedByHost) {
        addItem(@"Unpin for All", @"unpinForAll");
    } else if (self.allPinSlotsUsed) {
        // All 5 host-pin slots are full — show a greyed-out label.
        NSMenuItem *limitItem = [[NSMenuItem alloc] initWithTitle:@"Pin for All (max 5 reached)"
                                                           action:nil
                                                    keyEquivalent:@""];
        limitItem.enabled = NO;
        [menu addItem:limitItem];
    } else {
        addItem(@"Pin for All",   @"pinForAll");
    }
    [menu addItem:[NSMenuItem separatorItem]];
    // Role assignment is host-only — co-hosts do not see Make/Remove Co-Host.
    if (self.localUserCanAssignCoHost) {
        if (self.isCoHost) {
            NSMenuItem *removeCoHostItem = [[NSMenuItem alloc] initWithTitle:@"Remove Co-Host"
                                                                       action:@selector(moderationMenuItemClicked:)
                                                                keyEquivalent:@""];
            removeCoHostItem.target = self;
            removeCoHostItem.enabled = YES;
            removeCoHostItem.representedObject = @{@"tileKey": tileKey, @"action": @"removeCoHost"};
            [menu addItem:removeCoHostItem];
        } else {
            NSMenuItem *makeCoHostItem = [[NSMenuItem alloc] initWithTitle:@"Make Co-Host"
                                                                     action:@selector(moderationMenuItemClicked:)
                                                              keyEquivalent:@""];
            makeCoHostItem.target = self;
            makeCoHostItem.enabled = YES;
            makeCoHostItem.representedObject = @{@"tileKey": tileKey, @"action": @"makeCoHost"};
            [menu addItem:makeCoHostItem];
        }
    }
    // CANDIDATE MODE (interviewer-controlled toggle): only for an interview room's
    // candidate tiles — never the host's own tile (handled above) or a co-host's.
    if (self.interviewMode && !self.isHostParticipant && !self.isCoHost) {
        if (self.candidateNormalMode) {
            addItem(@"Return to Secure Interview Mode", @"candidateModeSecure");
        } else {
            addItem(@"Switch to Normal Mode", @"candidateModeNormal");
        }
    }
    addItem(@"Rename…", @"rename");
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *removeItem = [[NSMenuItem alloc] initWithTitle:@"Remove from Meeting"
                                                        action:@selector(moderationMenuItemClicked:)
                                                 keyEquivalent:@""];
    removeItem.target = self;
    removeItem.enabled = YES;
    removeItem.representedObject = @{@"tileKey": tileKey, @"action": @"remove"};
    // Destructive visual hint — no standard NSMenuItem API for red text pre-macOS 14,
    // so we use an attributed title with the system red color.
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[NSForegroundColorAttributeName] = [NSColor systemRedColor];
    removeItem.attributedTitle = [[NSAttributedString alloc]
                                  initWithString:@"Remove from Meeting"
                                  attributes:attrs];
    [menu addItem:removeItem];

    // Pop up directly below the button (in the tile's coordinate space)
    NSPoint origin = NSMakePoint(NSMinX(sender.frame), NSMinY(sender.frame));
    [menu popUpMenuPositioningItem:nil atLocation:origin inView:self];
}

- (void)moderationMenuItemClicked:(NSMenuItem *)item {
    NSDictionary<NSString *, NSString *> *info = item.representedObject;
    NSString *tileKey = info[@"tileKey"];
    NSString *action  = info[@"action"];
    if (self.moderationMenuHandler && tileKey.length > 0 && action.length > 0) {
        self.moderationMenuHandler(tileKey, action);
    }
}

@end

// ---------------------------------------------------------------------------
// InterRemoteVideoLayoutManager — Private interface
// ---------------------------------------------------------------------------
@interface InterRemoteVideoLayoutManager ()

/// Per-participant display names, keyed by participant identity string.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *participantDisplayNames;
/// Per-participant remote camera views, keyed by participant identity string.
@property (nonatomic, strong) NSMutableDictionary<NSString *, InterRemoteSampleBufferView *> *remoteCameraViews;
/// Insertion-order list of participant IDs so grid layout is deterministic.
@property (nonatomic, strong) NSMutableArray<NSString *> *cameraParticipantOrder;
/// Single screen share view (at most one active at a time).
@property (nonatomic, strong) InterRemoteVideoView *remoteScreenShareView;
/// Participant ID currently screen-sharing (nil when none).
@property (nonatomic, copy, nullable) NSString *screenShareParticipantId;
@property (nonatomic, strong, readwrite) InterParticipantOverlayView *participantOverlay;
@property (nonatomic, assign, readwrite) InterRemoteVideoLayoutMode layoutMode;

// -- Tile wrappers --

/// Per-tile wrapper views, keyed by tile key (participantId or kScreenShareTileKey).
@property (nonatomic, strong) NSMutableDictionary<NSString *, InterRemoteVideoTileView *> *tileViews;

/// Persisted co-host flag per participant identity. Outlives individual tile views so
/// that the crown badge is correctly restored when a tile is torn down and recreated.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *coHostStates;

/// Persisted host-camera-locked flag per participant identity. Same rationale as
/// coHostStates — survives layout mode changes that recreate tile views.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *hostCameraLockStates;

/// CANDIDATE MODE (interviewer-controlled toggle). Persisted normal-mode flag per
/// candidate identity — same rationale as hostCameraLockStates.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *candidateNormalModeStates;

/// Persisted host-participant flag per participant identity. When YES for a given identity,
/// that tile's moderation menu shows only pin/unpin (co-hosts cannot moderate the host).
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *hostParticipantStates;

/// Persisted camera-off flag per participant identity. YES means the avatar placeholder
/// is shown (participant present but no video). Survives tile teardown/recreation so the
/// placeholder state is correct after layout-mode changes. Set by presence (join) and
/// track/frame events; cleared when the first camera frame arrives.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *cameraOffStates;

// -- Spotlight --

/// Tile key currently shown on the main stage (nil = auto).
/// Auto: screen share is spotlighted when present; otherwise first camera.
@property (nonatomic, copy, nullable) NSString *spotlightedTileKey;

/// Ordered list of tile keys locked by host-forced spotlight (max 5).
/// When non-empty, click-to-spotlight is blocked for all participants.
@property (nonatomic, strong, nonnull) NSMutableArray<NSString *> *hostForcedSpotlightTileKeys;

/// Records whether grid mode was active at the moment the host first pinned a tile,
/// so it can be restored when all pins are cleared.
@property (nonatomic, assign) BOOL gridWasEnabledBeforePin;
/// Clip view wrapping the filmstrip content to allow vertical scrolling.
@property (nonatomic, strong) NSScrollView *filmstripScrollView;
/// Content view inside scroll view that holds filmstrip tiles.
@property (nonatomic, strong) NSView *filmstripContentView;

// -- Participant count badge --

/// Small label showing participant count (top-right corner).
@property (nonatomic, strong) NSTextField *participantCountBadge;

// -- Phase 7: Pagination state --

/// Current grid page (0-based).
@property (nonatomic, assign) NSUInteger currentGridPage;

/// Page indicator bar at bottom of grid area.
@property (nonatomic, strong) NSView *pageIndicatorBar;

/// Left arrow button for page navigation.
@property (nonatomic, strong) NSButton *pageLeftButton;

/// Right arrow button for page navigation.
@property (nonatomic, strong) NSButton *pageRightButton;

/// Page label showing "Page X of Y".
@property (nonatomic, strong) NSTextField *pageLabel;

/// Set of participant IDs currently visible (for track visibility callbacks).
@property (nonatomic, strong) NSMutableSet<NSString *> *visibleParticipantIds;
/// Finding #9: participants the visibility seam has already emitted at least one
/// event for. A participant joining while a HIDDEN grid page is showing is in
/// neither the old nor the new visible set, so the plain diff stays silent and
/// the SFU keeps streaming them at full rate. First grid encounter of an
/// off-page participant emits a one-shot disable; membership here prevents
/// re-emitting it every layout pass.
@property (nonatomic, strong) NSMutableSet<NSString *> *everSeenByVisibilityIds;

/// Tile recycling pool — reusable InterRemoteVideoView instances. [Phase 7.3.3]
/// Kept for screen-share view recycling; camera tiles now use InterRemoteSampleBufferView.
@property (nonatomic, strong) NSMutableArray<InterRemoteVideoView *> *recycledVideoViews;

/// Set of participant IDs for which a first-frame dispatch has already been queued
/// but not yet processed on the main thread. Prevents duplicate dispatches that would
/// otherwise cause repeated animated layout thrash (freeze + blank screen) when many
/// frames arrive from the background thread before the main thread creates the view.
/// Protected by _pendingFirstFrameLock.
@property (nonatomic, strong) NSMutableSet<NSString *> *pendingFirstFrameIdentifiers;

/// Spotlight key prior to auto-speaker-spotlight, for restoring after speaker stops. [Phase 7.4.2]
@property (nonatomic, copy, nullable) NSString *preAutoSpotlightKey;

/// Timer to revert auto-speaker-spotlight 3s after speaker stops. [Phase 7.4.2]
@property (nonatomic, strong, nullable) NSTimer *autoSpotlightRevertTimer;

/// When YES the user has explicitly clicked a filmstrip tile to pin a specific
/// participant in the main stage. Auto-spotlight will NOT override the stage tile
/// while this is set. The pin clears when the pinned participant leaves or the
/// layout mode is toggled.
@property (nonatomic, assign) BOOL spotlightIsPinnedByUser;

/// Identity of the last participant who was the active speaker.
/// Used as the stage-mode spotlight fallback so the last speaker stays in the main
/// stage even after they stop speaking (until a new speaker takes over).
@property (nonatomic, copy, nullable) NSString *lastActiveSpeakerIdentity;

// -- Grid mode: local self-view tile --

/// AVCaptureVideoPreviewLayer powering the local self-view tile. Deliberately a hardware
/// preview layer (zero-CPU) — NOT an InterRemoteSampleBufferView. It is hosted inside
/// `localVideoHostView`, which is the videoView of the common InterRemoteVideoTileView.
@property (nonatomic, strong, nullable) AVCaptureVideoPreviewLayer *localPreviewLayer;
/// Layer-backed NSView that hosts `localPreviewLayer` and serves as the videoView of the
/// local self-tile, so the tile's -layout sizes the preview exactly like a remote feed.
@property (nonatomic, strong, nullable) NSView *localVideoHostView;
/// The local self-view tile. Now the SAME InterRemoteVideoTileView used for every remote
/// participant (unified chrome: real name label, avatar on camera-off, mic/speaking
/// badges, spotlight-on-click), rather than a bespoke view with a hardcoded "You" label.
@property (nonatomic, strong, nullable) InterRemoteVideoTileView *localSelfTileView;
/// Floating toggle button (top-right) for switching between Grid and Stage views.
@property (nonatomic, strong, nullable) NSButton *layoutToggleButton;

/// Latest local self state from the roster snapshot. Stored so it can be (re)applied
/// whenever the layout-driven tile is (re)created in setupLocalSelfTileIfNeeded — the
/// snapshot is authoritative but the local tile's creation is layout-driven.
@property (nonatomic, assign) BOOL localSelfCameraOn;
@property (nonatomic, assign) BOOL localSelfMicMuted;
@property (nonatomic, assign) BOOL localSelfSpeaking;

@end

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// Call-layout UI metrics now live in the design system (InterCallLayout, via the
// InterDesignTokens @objc facade) — the SAME single source of truth the SwiftUI
// surface consumes. These macros bind the file's existing constant names to that
// source, so changing a value in DesignTokens.swift reflects here automatically
// with no per-call-site edits. Animation timing and pagination chrome stay local
// below (they are behavioral, not theme metrics).
// ---------------------------------------------------------------------------
#define kFilmstripWidthFraction ([InterDesignTokens callFilmstripWidthFraction])
#define kFilmstripMinWidth      ([InterDesignTokens callFilmstripMinWidth])
#define kFilmstripMaxWidth      ([InterDesignTokens callFilmstripMaxWidth])
#define kFilmstripTileGap       ([InterDesignTokens callFilmstripTileGap])
#define kFilmstripPadding       ([InterDesignTokens callFilmstripPadding])

static const CGFloat kAnimationDuration      = 0.3;
static const NSUInteger kDefaultMaxTilesPerPage = 25;  // Phase 7: 5×5 grid max before pagination
static const CGFloat kPageIndicatorHeight    = 30.0;
static const CGFloat kPageIndicatorPadding   = 8.0;

@implementation InterRemoteVideoLayoutManager {
    /// os_unfair_lock protecting pendingFirstFrameIdentifiers for lock-free
    /// first-frame dispatch deduplication. Must be declared as a raw ivar
    /// because os_unfair_lock is a value type, not an ObjC object.
    os_unfair_lock _pendingFirstFrameLock;
}

#pragma mark - Lifecycle

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (!self) return nil;

    self.wantsLayer = YES;
    self.layer.backgroundColor = [InterDesignTokens stageSurface].CGColor;

    self.participantDisplayNames = [NSMutableDictionary dictionary];
    self.remoteCameraViews   = [NSMutableDictionary dictionary];
    self.cameraParticipantOrder = [NSMutableArray array];
    self.tileViews                  = [NSMutableDictionary dictionary];
    self.hostForcedSpotlightTileKeys = [NSMutableArray array];
    self.coHostStates               = [NSMutableDictionary dictionary];
    self.hostCameraLockStates       = [NSMutableDictionary dictionary];
    self.candidateNormalModeStates  = [NSMutableDictionary dictionary];
    self.hostParticipantStates      = [NSMutableDictionary dictionary];
    self.cameraOffStates            = [NSMutableDictionary dictionary];

    // Filmstrip scroll view (hidden until screen-share + cameras mode)
    self.filmstripScrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.filmstripScrollView.drawsBackground = NO;
    self.filmstripScrollView.hasVerticalScroller = YES;
    self.filmstripScrollView.hasHorizontalScroller = NO;
    self.filmstripScrollView.autohidesScrollers = YES;
    self.filmstripScrollView.hidden = YES;
    self.filmstripContentView = [[NSView alloc] initWithFrame:NSZeroRect];
    self.filmstripContentView.wantsLayer = YES;
    self.filmstripScrollView.documentView = self.filmstripContentView;
    [self addSubview:self.filmstripScrollView];

    // Participant overlay — always on top of everything
    self.participantOverlay = [[InterParticipantOverlayView alloc] initWithFrame:self.bounds];
    self.participantOverlay.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.participantOverlay.hidden = YES;
    [self addSubview:self.participantOverlay];

    // Participant count badge — top-LEFT corner (keeps it away from the toggle button)
    self.participantCountBadge = [NSTextField labelWithString:@""];
    self.participantCountBadge.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    self.participantCountBadge.textColor = [NSColor whiteColor];
    self.participantCountBadge.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.6];
    self.participantCountBadge.drawsBackground = YES;
    self.participantCountBadge.alignment = NSTextAlignmentCenter;
    self.participantCountBadge.wantsLayer = YES;
    self.participantCountBadge.layer.cornerRadius = [InterDesignTokens callCountBadgeCornerRadius];
    self.participantCountBadge.layer.masksToBounds = YES;
    self.participantCountBadge.hidden = YES;
    [self addSubview:self.participantCountBadge];

    // Phase 7: Pagination UI
    self.maxTilesPerPage = kDefaultMaxTilesPerPage;
    self.currentGridPage = 0;
    self.visibleParticipantIds = [NSMutableSet set];
    self.everSeenByVisibilityIds = [NSMutableSet set];
    self.recycledVideoViews = [NSMutableArray array];
    self.pendingFirstFrameIdentifiers = [NSMutableSet set];
    _pendingFirstFrameLock = OS_UNFAIR_LOCK_INIT;

    self.pageIndicatorBar = [[NSView alloc] initWithFrame:NSZeroRect];
    self.pageIndicatorBar.wantsLayer = YES;
    self.pageIndicatorBar.layer.backgroundColor = [NSColor colorWithWhite:0.1 alpha:0.85].CGColor;
    self.pageIndicatorBar.layer.cornerRadius = [InterDesignTokens callPageIndicatorCornerRadius];
    self.pageIndicatorBar.hidden = YES;
    [self addSubview:self.pageIndicatorBar];

    self.pageLeftButton = [NSButton buttonWithTitle:@"◀" target:self action:@selector(previousGridPage)];
    self.pageLeftButton.bezelStyle = NSBezelStyleRounded;
    self.pageLeftButton.font = [NSFont systemFontOfSize:14];
    [self.pageIndicatorBar addSubview:self.pageLeftButton];

    self.pageRightButton = [NSButton buttonWithTitle:@"▶" target:self action:@selector(nextGridPage)];
    self.pageRightButton.bezelStyle = NSBezelStyleRounded;
    self.pageRightButton.font = [NSFont systemFontOfSize:14];
    [self.pageIndicatorBar addSubview:self.pageRightButton];

    self.pageLabel = [NSTextField labelWithString:@""];
    self.pageLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    self.pageLabel.textColor = [NSColor whiteColor];
    self.pageLabel.alignment = NSTextAlignmentCenter;
    [self.pageIndicatorBar addSubview:self.pageLabel];

    self.layoutMode = InterRemoteVideoLayoutModeNone;
    self.allowsManualSpotlightSelection = YES;
    self.compactPreviewMode = NO;
    // Enable auto-spotlight by default so active speaker is always promoted to
    // the main stage in stage+filmstrip mode, matching screen-share behaviour.
    self.autoSpotlightActiveSpeaker = YES;

    // Load persisted grid layout preference (default YES = equal grid).
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{kInterPreferGridLayoutKey: @YES}];
    BOOL preferGrid = [[NSUserDefaults standardUserDefaults] boolForKey:kInterPreferGridLayoutKey];
    _gridLayoutEnabled = preferGrid;
    _preferStageLayoutForMultipleCameras = !preferGrid;

    // Floating layout toggle button (top-right of the video area).
    [self setupLayoutToggleButton];

    return self;
}

#pragma mark - Computed Properties

- (NSUInteger)remoteCameraCount {
    return self.remoteCameraViews.count;
}

#pragma mark - Host Mode (per-participant moderation menus)

- (void)setIsHostMode:(BOOL)isHostMode {
    _isHostMode = isHostMode;
    __weak InterRemoteVideoLayoutManager *weakSelf = self;
    // Update all existing remote tiles — screen share never gets the menu
    for (NSString *key in self.tileViews) {
        InterRemoteVideoTileView *tile = self.tileViews[key];
        BOOL eligible = isHostMode && ![key isEqualToString:kScreenShareTileKey];
        tile.showsModerationMenu = eligible;
        if (eligible && !tile.moderationMenuHandler) {
            tile.moderationMenuHandler = ^(NSString *tileKey, NSString *action) {
                __strong InterRemoteVideoLayoutManager *s = weakSelf;
                if (s && s.moderationActionHandler) {
                    s.moderationActionHandler(tileKey, action);
                }
            };
        } else if (!eligible) {
            tile.moderationMenuHandler = nil;
        }
    }
}

- (void)setLocalUserCanAssignCoHost:(BOOL)canAssign {
    _localUserCanAssignCoHost = canAssign;
    for (NSString *key in self.tileViews) {
        self.tileViews[key].localUserCanAssignCoHost = canAssign;
    }
}

- (void)setGlobalMuteActive:(BOOL)globalMuteActive {
    _globalMuteActive = globalMuteActive;
    for (NSString *key in self.tileViews) {
        self.tileViews[key].globalMuteActive = globalMuteActive;
    }
}

- (void)setGlobalCameraLockActive:(BOOL)globalCameraLockActive {
    _globalCameraLockActive = globalCameraLockActive;
    for (NSString *key in self.tileViews) {
        self.tileViews[key].globalCameraLockActive = globalCameraLockActive;
    }
}

- (void)setInterviewMode:(BOOL)interviewMode {
    _interviewMode = interviewMode;
    for (NSString *key in self.tileViews) {
        self.tileViews[key].interviewMode = interviewMode;
    }
}

#pragma mark - Grid Layout Toggle

- (void)setGridLayoutEnabled:(BOOL)gridLayoutEnabled {
    if (_gridLayoutEnabled == gridLayoutEnabled) return;
    _gridLayoutEnabled = gridLayoutEnabled;
    // Write directly to ivars so we don't trigger redundant layout passes.
    _preferStageLayoutForMultipleCameras = !gridLayoutEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:gridLayoutEnabled forKey:kInterPreferGridLayoutKey];

    // Cancel any pending auto-spotlight revert timer — the saved pre-auto key belongs
    // to the previous mode and would restore the wrong tile after the switch.
    // Also release any user pin since the user is explicitly choosing a new layout.
    [self.autoSpotlightRevertTimer invalidate];
    self.autoSpotlightRevertTimer = nil;
    self.preAutoSpotlightKey = nil;
    self.spotlightIsPinnedByUser = NO;

    [self updateLayoutToggleButton];
    [self updateLayoutAnimated:YES];
}

#pragma mark - Local capture

/// Custom setter: creates the AVCaptureVideoPreviewLayer immediately so it
/// attaches to the session once, before any layout pass. Creating it lazily
/// inside arrangeCameraGridInRect: (called during layout) would briefly contend
/// with the camera capture thread and back up the CMIO stream queue.
- (void)setLocalCaptureSession:(AVCaptureSession *)localCaptureSession {
    if (_localCaptureSession == localCaptureSession) return;

    // Tear down old tile and preview layer.
    if (self.localPreviewLayer) {
        [self.localPreviewLayer removeFromSuperlayer];
        self.localPreviewLayer = nil;
    }
    if (self.localSelfTileView) {
        [self.localSelfTileView removeFromSuperview];
        self.localSelfTileView  = nil;
        self.localVideoHostView = nil;
    }

    // If the user had pinned themselves in the spotlight, release the pin now
    // so the layout doesn't try to render a torn-down tile.
    if ([self.spotlightedTileKey isEqualToString:kLocalSelfTileKey]) {
        self.spotlightIsPinnedByUser = NO;
        [self updateManualSpotlightTileKey:nil];
    }

    _localCaptureSession = localCaptureSession;

    // Pre-create the preview layer so it is attached to the session now,
    // not inside a layout pass later.
    if (localCaptureSession) {
        AVCaptureVideoPreviewLayer *preview = [AVCaptureVideoPreviewLayer layerWithSession:localCaptureSession];
        preview.videoGravity = AVLayerVideoGravityResizeAspect;
        preview.frame = CGRectMake(0, 0, 1, 1);  // sized during tile placement
        // Mirror to match remote tiles (which render with isMirrored = YES). Applied here
        // where the connection is freshly available, and again in setupLocalSelfTileIfNeeded
        // as a safety net in case the connection was not ready at creation time.
        if (preview.connection) {
            preview.connection.automaticallyAdjustsVideoMirroring = NO;
            preview.connection.videoMirrored = YES;
        }
        self.localPreviewLayer = preview;
    }

    // Re-layout so computeLayoutMode picks up the new effective camera count.
    [self updateLayoutAnimated:NO];
}

- (void)refreshLocalPreviewLayout {
    // Re-run the layout pass so arrangeCameraGridInRect: explicitly sets
    // localPreviewLayer.frame, which triggers AVSampleBufferDisplayLayer
    // to re-initialize its rendering pipeline after a camera disable/re-enable cycle.
    // Without this, localPreviewLayer can remain blank even though the session has
    // a live video input, because the backing display layer never receives a CALayer
    // property change to wake it up (unlike the control-panel _previewLayer which
    // gets an affineTransform update via updatePreviewMirroringPolicyOnMainThread).
    if (!self.localPreviewLayer || !self.localCaptureSession) return;

    // Resetting the session reference on the layer forces AVCaptureVideoPreviewLayer
    // to re-attach its internal sample buffer connection, reliably clearing any
    // stuck/paused state.
    self.localPreviewLayer.session = self.localCaptureSession;

    // Re-run layout so the tile is (re-)added to the hierarchy with correct geometry.
    [self updateLayoutAnimated:NO];
}

- (void)setupLayoutToggleButton {
    self.layoutToggleButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    self.layoutToggleButton.bezelStyle = NSBezelStyleRounded;
    self.layoutToggleButton.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    self.layoutToggleButton.wantsLayer = YES;
    [self.layoutToggleButton setTarget:self];
    [self.layoutToggleButton setAction:@selector(handleLayoutToggle:)];
    self.layoutToggleButton.hidden = YES;
    // Place the toggle button as the TOPMOST subview — above the badge and overlay
    // so nothing can ever sit in front of it and prevent clicks.
    [self addSubview:self.layoutToggleButton positioned:NSWindowAbove relativeTo:nil];
    [self updateLayoutToggleButton];
    [self repositionLayoutToggleButton];
}

- (void)updateLayoutToggleButton {
    // Count ALL renderable video tiles: remote cameras + local self-view.
    // 1 remote + self-view = 2 tiles → toggle is meaningful (grid shows both
    // tiles; stage collapses to 1 full-screen remote + empty filmstrip).
    // 0 or 1 tile total → both modes are identical, hide the toggle.
    NSUInteger tileCount = self.remoteCameraViews.count
                         + (self.localCaptureSession != nil ? 1 : 0);
    BOOL shouldShow = (tileCount >= 2 &&
                       !self.compactPreviewMode &&
                       !self.screenShareParticipantId);
    self.layoutToggleButton.hidden = !shouldShow;
    // Title describes the mode the user will SWITCH TO.
    self.layoutToggleButton.title = self.gridLayoutEnabled ? @"Stage" : @"Grid";
}

- (void)repositionLayoutToggleButton {
    CGFloat btnW = 62.0, btnH = 24.0, margin = 10.0;

    // In camera-only stage mode the filmstrip occupies the right side.
    // Keep the button within the main stage area so it never overlaps
    // the filmstrip thumbnails (which would block interaction on both).
    // Stage mode: grid is off and there are enough renderable tiles.
    // Counts as stage when there are 2+ remote cameras, OR 1 remote camera plus
    // the local self-view (which appears in the filmstrip in stage mode).
    BOOL hasStageTileCount = (self.remoteCameraViews.count >= 2 ||
                              (self.remoteCameraViews.count >= 1 && self.localCaptureSession != nil));
    BOOL isStageMode = (!self.gridLayoutEnabled &&
                        !self.screenShareParticipantId &&
                        hasStageTileCount &&
                        !self.compactPreviewMode);

    CGFloat rightBound;
    if (isStageMode) {
        CGFloat filmstripW = self.bounds.size.width * kFilmstripWidthFraction;
        filmstripW = MAX(filmstripW, kFilmstripMinWidth);
        filmstripW = MIN(filmstripW, kFilmstripMaxWidth);
        // Place button flush against the filmstrip left edge.
        rightBound = self.bounds.size.width - filmstripW - margin;
    } else {
        rightBound = self.bounds.size.width - margin;
    }

    self.layoutToggleButton.frame = NSMakeRect(
        rightBound - btnW,
        self.bounds.size.height - btnH - margin,
        btnW, btnH);
}

- (IBAction)handleLayoutToggle:(id)sender {
    self.gridLayoutEnabled = !self.gridLayoutEnabled;
}

#pragma mark - Local Self-View Tile

- (void)setupLocalSelfTileIfNeeded {
    // Guard: tile already built, or preview layer not yet ready.
    if (self.localSelfTileView || !self.localPreviewLayer) return;

    // Host NSView for the hardware preview layer. This becomes the tile's videoView, so
    // the common tile's -layout sizes it exactly like a remote feed (the preview layer
    // autoresizes within it). Mirror to MATCH remote tiles (which render isMirrored=YES),
    // so the host sees their own tile and every remote tile with the same handedness.
    NSView *host = [[NSView alloc] initWithFrame:NSZeroRect];
    host.wantsLayer = YES;
    host.layer.backgroundColor = [NSColor blackColor].CGColor;
    AVCaptureVideoPreviewLayer *preview = self.localPreviewLayer;
    preview.connection.automaticallyAdjustsVideoMirroring = NO;
    preview.connection.videoMirrored = YES;
    preview.frame = host.bounds;
    preview.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [host.layer addSublayer:preview];
    self.localVideoHostView = host;

    // Build the local tile through the SAME class used for every remote participant.
    // Spotlight-on-click, name label, avatar, mic/speaking badges all come for free.
    InterRemoteVideoTileView *tile =
        [[InterRemoteVideoTileView alloc] initWithVideoView:host
                                                    tileKey:kLocalSelfTileKey
                                                displayName:[self displayNameForTileKey:kLocalSelfTileKey]];
    tile.spotlightTarget = self;
    tile.spotlightAction = @selector(handleTileClicked:);

    self.localSelfTileView = tile;

    // Apply the latest known local state (the snapshot is authoritative but the tile is
    // created on demand by the layout pass, which may run after the snapshot arrived).
    [self applyStoredLocalSelfState];
}

/// Apply the latest roster-snapshot local state to the local self-tile if it exists.
/// Keeps the local tile snapshot-authoritative like every remote tile.
- (void)applyStoredLocalSelfState {
    InterRemoteVideoTileView *tile = self.localSelfTileView;
    if (!tile) return;
    NSString *name = [self displayNameForTileKey:kLocalSelfTileKey];
    tile.nameLabel.stringValue = name;
    [tile updateAvatarInitialFromDisplayName:name];
    [tile setCameraOff:!self.localSelfCameraOn];
    tile.isMicMuted = self.localSelfMicMuted;
    tile.isSpeaking = self.localSelfSpeaking;
}


#pragma mark - Tile Factory

/// Returns display name for a tile key. Screen share → "Screen Share", camera → registered display name.
- (NSString *)displayNameForTileKey:(NSString *)key {
    if ([key isEqualToString:kScreenShareTileKey]) {
        return @"Screen Share";
    }
    NSString *registeredName = self.participantDisplayNames[key];
    if (registeredName.length > 0) return registeredName;
    // The local self-tile falls back to "You" until the roster snapshot supplies the
    // real (or renamed) display name — never the raw "__localself__" key.
    if ([key isEqualToString:kLocalSelfTileKey]) return @"You";
    return key;
}

- (void)registerDisplayName:(NSString *)displayName forParticipant:(NSString *)participantId {
    if (!participantId || participantId.length == 0) return;
    self.participantDisplayNames[participantId] = displayName ?: participantId;

    // Update existing tile label if the tile was already created before the name arrived.
    InterRemoteVideoTileView *tile = self.tileViews[participantId];
    if (tile) {
        tile.nameLabel.stringValue = [self displayNameForTileKey:participantId];
        [tile updateAvatarInitialFromDisplayName:[self displayNameForTileKey:participantId]];
    }
}

// [Phase 8.2.3] Show/hide hand-raise badge on participant tile.
- (void)setHandRaised:(BOOL)raised forParticipant:(NSString *)participantId {
    if (!participantId || participantId.length == 0) return;
    InterRemoteVideoTileView *tile = self.tileViews[participantId];
    if (tile) {
        tile.handRaised = raised;
    }
}

- (void)setMicMuted:(BOOL)muted forParticipant:(NSString *)participantId {
    if (!participantId || participantId.length == 0) return;
    InterRemoteVideoTileView *tile = self.tileViews[participantId];
    if (tile) {
        tile.isMicMuted = muted;
    }
}

- (void)setHostMuted:(BOOL)hostMuted forParticipant:(NSString *)participantId {
    if (!participantId || participantId.length == 0) return;
    InterRemoteVideoTileView *tile = self.tileViews[participantId];
    if (tile) {
        tile.isHostMuted = hostMuted;
    }
}

- (void)setIsCoHost:(BOOL)isCoHost forParticipant:(NSString *)identity {
    if (!identity || identity.length == 0) return;
    // Persist so the flag survives tile teardown/recreation.
    self.coHostStates[identity] = @(isCoHost);
    InterRemoteVideoTileView *tile = self.tileViews[identity];
    if (tile) {
        tile.isCoHost = isCoHost;
    }
}

- (void)setIsHostParticipant:(BOOL)isHost forParticipant:(NSString *)identity {
    if (!identity || identity.length == 0) return;
    // Persist so the flag survives tile teardown/recreation.
    self.hostParticipantStates[identity] = @(isHost);
    InterRemoteVideoTileView *tile = self.tileViews[identity];
    if (tile) {
        tile.isHostParticipant = isHost;
    }
}

- (void)setIsHostCameraLocked:(BOOL)locked forParticipant:(NSString *)identity {
    if (!identity || identity.length == 0) return;
    // Persist so the flag survives tile teardown/recreation.
    self.hostCameraLockStates[identity] = @(locked);
    InterRemoteVideoTileView *tile = self.tileViews[identity];
    if (tile) {
        tile.isHostCameraLocked = locked;
    }
}

- (void)clearAllHostCameraLocks {
    [self.hostCameraLockStates removeAllObjects];
    for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
        tile.isHostCameraLocked = NO;
    }
}

// CANDIDATE MODE (interviewer-controlled toggle).
- (void)setCandidateNormalMode:(BOOL)normal forParticipant:(NSString *)identity {
    if (!identity || identity.length == 0) return;
    // Persist so the flag survives tile teardown/recreation.
    self.candidateNormalModeStates[identity] = @(normal);
    InterRemoteVideoTileView *tile = self.tileViews[identity];
    if (tile) {
        tile.candidateNormalMode = normal;
    }
}

- (void)clearAllCandidateModes {
    [self.candidateNormalModeStates removeAllObjects];
    for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
        tile.candidateNormalMode = NO;
    }
}

- (void)setHostForcedSpotlightTileKeys:(NSArray<NSString *> * _Nullable)tileKeys animated:(BOOL)animated {
    NSArray<NSString *> *incoming = tileKeys ?: @[];

    // Clear isPinnedByHost and allPinSlotsUsed on all currently tracked tiles.
    for (NSString *key in self.hostForcedSpotlightTileKeys) {
        InterRemoteVideoTileView *tile = self.tileViews[key];
        tile.isPinnedByHost = NO;
    }
    for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
        tile.allPinSlotsUsed = NO;
    }

    BOOL wasEmpty = (self.hostForcedSpotlightTileKeys.count == 0);
    [self.hostForcedSpotlightTileKeys setArray:incoming];

    if (incoming.count > 0) {
        // Transition from no-pin to first pin: save grid state and switch to stage.
        if (wasEmpty && _gridLayoutEnabled) {
            self.gridWasEnabledBeforePin = YES;
            // Bypass the public setter (which writes to UserDefaults) — flip raw flags.
            _gridLayoutEnabled = NO;
            _preferStageLayoutForMultipleCameras = YES;
            [self updateLayoutToggleButton];
        }
        // Mark all incoming tiles as pinned.
        for (NSString *key in incoming) {
            InterRemoteVideoTileView *tile = self.tileViews[key];
            tile.isPinnedByHost = YES;
        }
        // When all 5 slots are full, tell non-pinned tiles so their menu can grey out.
        if (incoming.count >= 5) {
            for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
                if (!tile.isPinnedByHost) tile.allPinSlotsUsed = YES;
            }
        }
        // Point single-spotlight at first pinned tile (used by compact and single-pin paths).
        [self updateManualSpotlightTileKey:incoming.firstObject];
    } else {
        // All pins cleared — restore the user's previous grid preference.
        if (self.gridWasEnabledBeforePin) {
            self.gridWasEnabledBeforePin = NO;
            _gridLayoutEnabled = YES;
            _preferStageLayoutForMultipleCameras = NO;
            [self updateLayoutToggleButton];
        }
        [self updateManualSpotlightTileKey:nil];
    }
    [self updateLayoutAnimated:animated];
}

/// Wraps an InterRemoteVideoView in a tile (or returns existing tile).
- (InterRemoteVideoTileView *)tileForKey:(NSString *)key videoView:(NSView *)videoView {
    InterRemoteVideoTileView *tile = self.tileViews[key];
    if (tile) {
        // Ensure the video view is still the correct one
        if (tile.videoView != videoView) {
            [tile.videoView removeFromSuperview];
            tile.videoView = videoView;
            videoView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [tile addSubview:videoView positioned:NSWindowBelow relativeTo:tile.nameLabel];
        }
        return tile;
    }

    tile = [[InterRemoteVideoTileView alloc] initWithVideoView:videoView
                                                       tileKey:key
                                                   displayName:[self displayNameForTileKey:key]];
    tile.spotlightTarget = self;
    tile.spotlightAction = @selector(handleTileClicked:);

    // Apply active speaker highlight immediately if this new tile matches the
    // current speaker. Fixes a race where setActiveSpeakerIdentity: fires before
    // the tile exists (e.g. KVO initial on mode entry while the remote participant
    // is already speaking). Without this, the green border never appears until the
    // speaker briefly pauses and resumes (triggering a value change).
    if (![key isEqualToString:kScreenShareTileKey] &&
        _activeSpeakerIdentity.length > 0 &&
        [key isEqualToString:_activeSpeakerIdentity]) {
        tile.isSpeaking = YES;
    }

    // Wire per-participant moderation menu for host/co-host
    if (_isHostMode && ![key isEqualToString:kScreenShareTileKey]) {
        tile.showsModerationMenu = YES;
        __weak InterRemoteVideoLayoutManager *weakSelf = self;
        tile.moderationMenuHandler = ^(NSString *tileKey, NSString *action) {
            __strong InterRemoteVideoLayoutManager *s = weakSelf;
            if (s && s.moderationActionHandler) {
                s.moderationActionHandler(tileKey, action);
            }
        };
    }

    // Restore persisted moderation flags so badges survive tile teardown/recreation.
    if (![key isEqualToString:kScreenShareTileKey]) {
        NSNumber *coHost = self.coHostStates[key];
        if (coHost) tile.isCoHost = coHost.boolValue;
        NSNumber *cameraLocked = self.hostCameraLockStates[key];
        if (cameraLocked) tile.isHostCameraLocked = cameraLocked.boolValue;
        NSNumber *isHost = self.hostParticipantStates[key];
        if (isHost) tile.isHostParticipant = isHost.boolValue;
        // CANDIDATE MODE (interviewer-controlled toggle): restore so the badge/menu
        // survive tile recreation.
        NSNumber *candidateNormalMode = self.candidateNormalModeStates[key];
        if (candidateNormalMode) tile.candidateNormalMode = candidateNormalMode.boolValue;
        tile.localUserCanAssignCoHost = _localUserCanAssignCoHost;
        // Room-wide moderation facts feed the cause-derived mic menu on this tile.
        tile.globalMuteActive = _globalMuteActive;
        tile.globalCameraLockActive = _globalCameraLockActive;
        tile.interviewMode = _interviewMode;
        // Restore camera-off (avatar placeholder) state so it survives tile recreation.
        // Default to YES (avatar) when the state is unknown — NEVER NO. A camera tile
        // whose state is not yet known must show the avatar, not an empty video view:
        // defaulting to NO renders a BLANK tile (avatar hidden, no frames) until a
        // snapshot corrects it, and if this recreation happens from a layout pass the
        // correction may never come (the "host tile goes blank on the participant's
        // first camera publish" bug). This matches the roster default (cameraMuted=true)
        // and ensureTileForParticipant:, which both assume camera-off until proven on.
        NSNumber *camOff = self.cameraOffStates[key];
        if (!camOff) {
            NSLog(@"[CB] TILE-RECREATE …%@ camOffState=nil→YES", [key substringFromIndex:MAX(0,(NSInteger)key.length-5)]);
        }
        tile.cameraOff = camOff ? camOff.boolValue : YES;
    }

    self.tileViews[key] = tile;
    return tile;
}

/// Remove a tile by key.
- (void)removeTileForKey:(NSString *)key {
    InterRemoteVideoTileView *tile = self.tileViews[key];
    if (tile) {
        [tile removeFromSuperview];
        [self.tileViews removeObjectForKey:key];
    }
}

#pragma mark - View Factory (low-level)

- (InterRemoteSampleBufferView *)cameraViewForParticipant:(NSString *)participantId {
    InterRemoteSampleBufferView *view = self.remoteCameraViews[participantId];
    if (!view) {
        view = [[InterRemoteSampleBufferView alloc] initWithFrame:self.bounds];
        view.hidden = YES;
        view.isMirrored = YES;  // Mirror camera feeds for natural appearance
        self.remoteCameraViews[participantId] = view;
        [self.cameraParticipantOrder addObject:participantId];
    }
    return view;
}

- (InterRemoteVideoView *)screenShareView {
    if (!self.remoteScreenShareView) {
        self.remoteScreenShareView = [[InterRemoteVideoView alloc] initWithFrame:self.bounds];
        self.remoteScreenShareView.hidden = YES;
    }
    return self.remoteScreenShareView;
}

#pragma mark - Presence-Driven Tiles

- (void)addRemoteParticipant:(NSString *)participantId displayName:(NSString *)displayName {
    if (participantId.length == 0) return;

    // SINGLE SOURCE OF TRUTH: remote tile lifecycle (create/remove) and per-tile state
    // (cameraOff, mic, hand, speaking) are owned EXCLUSIVELY by the roster → snapshot →
    // applyParticipantSnapshot path. This legacy presence hook now only registers the
    // display name so labels are ready early; it must NOT create camera views or tiles
    // or trigger layout. Creating tiles here races the snapshot reconciler and lets one
    // participant's join/leave mutate another participant's tile (the "missing host tile"
    // and "tile affected by unrelated events" bugs). The snapshot creates the tile from
    // roster.participantJoined, which is seeded by attach / participantDidConnect /
    // reseedPresence / didSubscribeTrack.
    if (displayName.length > 0) {
        self.participantDisplayNames[participantId] = displayName;
        InterRemoteVideoTileView *existing = self.tileViews[participantId];
        if (existing) {
            existing.nameLabel.stringValue = [self displayNameForTileKey:participantId];
            [existing updateAvatarInitialFromDisplayName:[self displayNameForTileKey:participantId]];
        }
    }
}

- (void)removeRemoteParticipant:(NSString *)participantId {
    if (participantId.length == 0) return;
    NSLog(@"[CB] LEGACY-REMOVE …%@ (ignored — snapshot owns removal)", [participantId substringFromIndex:MAX(0,(NSInteger)participantId.length-5)]);
    // SINGLE SOURCE OF TRUTH: tile removal is owned EXCLUSIVELY by applyParticipantSnapshot,
    // which tears down any tile not present in the latest roster snapshot (and runs the full
    // cleanup via removeCameraViewForParticipant). This legacy hook is intentionally a no-op:
    // a stray, duplicate, or mis-ordered leave event must never remove a tile that the roster
    // still considers present. roster.participantLeft (from participantDidDisconnect) drives
    // the authoritative removal through the snapshot.
}

#pragma mark - Presence-Driven Reconciler (snapshot-based)

/// Create a tile for the given identity if it doesn't exist yet. The tile starts with
/// the avatar placeholder shown (cameraOff = YES). The reconciler sets the final state.
- (void)ensureTileForParticipant:(NSString *)identity displayName:(NSString *)displayName {
    if (self.tileViews[identity]) { return; }
    if (displayName.length > 0) {
        self.participantDisplayNames[identity] = displayName;
    }
    InterRemoteSampleBufferView *videoView = [self cameraViewForParticipant:identity];
    InterRemoteVideoTileView *tile = [self tileForKey:identity videoView:videoView];
    [tile updateAvatarInitialFromDisplayName:[self displayNameForTileKey:identity]];
    [tile setCameraOff:YES];   // avatar until first frame flips cameraOn in the snapshot
}

- (void)applyParticipantSnapshot:(NSArray<InterParticipantSnapshotEntry *> *)entries {
    NSAssert([NSThread isMainThread], @"applyParticipantSnapshot: must run on main");

    // 1. Build the set of remote identities the snapshot wants on screen.
    NSMutableSet<NSString *> *wantedRemote = [NSMutableSet set];
    InterParticipantSnapshotEntry *localEntry = nil;
    for (InterParticipantSnapshotEntry *e in entries) {
        if (e.isLocal) { localEntry = e; continue; }
        [wantedRemote addObject:e.identity];
    }

    // 2. Removals: any current remote tile not in the snapshot is torn down.
    NSArray<NSString *> *currentKeys = self.tileViews.allKeys.copy;
    for (NSString *key in currentKeys) {
        if ([key isEqualToString:@"__screenshare__"] || [key isEqualToString:@"__localself__"]) {
            continue;
        }
        if (![wantedRemote containsObject:key]) {
            [self removeCameraViewForParticipant:key];
        }
    }

    // 3. Additions + updates for remote entries.
    for (InterParticipantSnapshotEntry *e in entries) {
        if (e.isLocal) { continue; }
        [self ensureTileForParticipant:e.identity displayName:e.displayName];
        InterRemoteVideoTileView *tile = self.tileViews[e.identity];
        if (!tile) { continue; }

        // State is DERIVED from the snapshot every pass — avatar can never float over
        // a live feed because its visibility is recomputed here, not mutated ad-hoc.
        [tile updateAvatarInitialFromDisplayName:e.displayName];
        tile.nameLabel.stringValue = e.displayName;
        NSLog(@"[CB] SNAP …%@ camOn=%d (muted=%@ firstFrame=%@)",
              [e.identity substringFromIndex:MAX(0,(NSInteger)e.identity.length-5)],
              e.cameraOn, self.cameraOffStates[e.identity], self.cameraOffStates[e.identity]);
        [tile setCameraOff:!e.cameraOn];
        // Persist so tileForKey: restores correctly after tile teardown/recreation.
        self.cameraOffStates[e.identity] = @(!e.cameraOn);
        tile.isMicMuted = e.micMuted;
        [tile setHandRaised:e.handRaised];
        tile.isSpeaking = e.isSpeaking;
        // Register display name so displayNameForTileKey: returns the latest value.
        if (e.displayName.length > 0) {
            self.participantDisplayNames[e.identity] = e.displayName;
        }
    }

    // 4. Local self entry: drive the local self-tile from the snapshot, exactly like a
    // remote tile (unified path). The tile is created on demand by the layout pass, so
    // store the latest state and register the name; applyStoredLocalSelfState reapplies it
    // both here (if the tile already exists) and at tile-creation time.
    if (localEntry) {
        self.localSelfCameraOn = localEntry.cameraOn;
        self.localSelfMicMuted = localEntry.micMuted;
        self.localSelfSpeaking = localEntry.isSpeaking;
        if (localEntry.displayName.length > 0) {
            self.participantDisplayNames[kLocalSelfTileKey] = localEntry.displayName;
        }
        [self applyStoredLocalSelfState];
    }

    // 5. Keep count + active-speaker bookkeeping in sync, then lay out.
    self.remoteParticipantCount = wantedRemote.count;
    NSString *speaker = @"";
    for (InterParticipantSnapshotEntry *e in entries) {
        if (e.isSpeaking) { speaker = e.identity; break; }
    }
    self.activeSpeakerIdentity = speaker;
    [self updateLayoutAnimated:NO];
}

- (void)removeCameraViewForParticipant:(NSString *)participantId {
    NSLog(@"[CB] REMOVE-CAMVIEW …%@", [participantId substringFromIndex:MAX(0,(NSInteger)participantId.length-5)]);
    // Clear any pending first-frame dispatch so a stale dispatch does not
    // recreate the tile after the participant has already left.
    os_unfair_lock_lock(&_pendingFirstFrameLock);
    [self.pendingFirstFrameIdentifiers removeObject:participantId];
    os_unfair_lock_unlock(&_pendingFirstFrameLock);

    InterRemoteSampleBufferView *view = self.remoteCameraViews[participantId];
    if (view) {
        [self removeTileForKey:participantId];
        [view shutdownRendering];
        [view removeFromSuperview];
        [self.remoteCameraViews removeObjectForKey:participantId];
        [self.cameraParticipantOrder removeObject:participantId];
        [self.participantDisplayNames removeObjectForKey:participantId];
    }

    // Clear persisted camera-off (placeholder) state for this participant.
    [self.cameraOffStates removeObjectForKey:participantId];

    // Remove from visible set
    [self.visibleParticipantIds removeObject:participantId];
    // Finding #9: forget the one-shot marker — if the same identity rejoins,
    // their fresh publication starts enabled and must be re-evaluated.
    [self.everSeenByVisibilityIds removeObject:participantId];

    // If the removed camera was spotlighted, reset to auto and release any
    // user pin so the layout reverts to speaker-auto immediately.
    if ([self.spotlightedTileKey isEqualToString:participantId]) {
        self.spotlightIsPinnedByUser = NO;
        [self.autoSpotlightRevertTimer invalidate];
        self.autoSpotlightRevertTimer = nil;
        self.preAutoSpotlightKey = nil;
        [self updateManualSpotlightTileKey:nil];
    }

    // If the departed participant was host-force-pinned, remove them from the
    // pinned list and re-apply so the layout re-renders correctly.
    // On the host side this also causes the host to re-broadcast the updated
    // list via AppDelegate's response to the local delegate call.
    if ([self.hostForcedSpotlightTileKeys containsObject:participantId]) {
        NSMutableArray<NSString *> *pruned = [self.hostForcedSpotlightTileKeys mutableCopy];
        [pruned removeObject:participantId];
        [self setHostForcedSpotlightTileKeys:pruned animated:YES];
        // Notify the host (AppDelegate) so it can re-broadcast the updated list
        // to all remote clients via the moderation controller DataChannel.
        if (self.hostForcedSpotlightChangedHandler) {
            self.hostForcedSpotlightChangedHandler([pruned copy]);
        }
    }
}

#pragma mark - Frame Routing

- (void)handleRemoteCameraFrame:(CVPixelBufferRef)pixelBuffer fromParticipant:(NSString *)participantId {
    InterRemoteSampleBufferView *view = self.remoteCameraViews[participantId];
    if (view) {
        [view updateFrame:pixelBuffer];
        // cameraOff state (avatar vs. live video) is driven exclusively by the
        // roster → snapshot → applyParticipantSnapshot path, which runs on the
        // main thread via cameraFirstFrame → emitNow. Do NOT mutate cameraOffStates
        // or tile.cameraOff here — this callback runs on the WebRTC decode thread
        // and those mutations race with main-thread mute handlers, causing the
        // "frozen frame / avatar flicker" bug on rapid toggles.
        return;
    }

    // ── First frame from a new participant ──────────────────────────────────
    // Guard: only queue ONE dispatch per participant until the main thread
    // creates the view. Without this, a 30 fps stream arriving before the
    // main thread processes the first dispatch would queue ~30 identical
    // dispatch blocks per second. Each block calls updateLayoutAnimated:
    // which detaches and re-adds tiles on every call, causing animated
    // layout thrash that freezes the host UI and leaves the screen blank.
    os_unfair_lock_lock(&_pendingFirstFrameLock);
    BOOL alreadyPending = [self.pendingFirstFrameIdentifiers containsObject:participantId];
    if (!alreadyPending) {
        [self.pendingFirstFrameIdentifiers addObject:participantId];
    }
    os_unfair_lock_unlock(&_pendingFirstFrameLock);

    if (alreadyPending) {
        // A dispatch is already in flight; drop this frame. The view will
        // be created by the pending dispatch, after which subsequent frames
        // take the lock-free fast path above.
        return;
    }

    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(dispatch_get_main_queue(), ^{
        // Remove pending flag before creating the view so that any frames
        // that arrive between now and remoteCameraViews being populated
        // fall through to the fast path once the view is visible.
        os_unfair_lock_lock(&self->_pendingFirstFrameLock);
        [self.pendingFirstFrameIdentifiers removeObject:participantId];
        os_unfair_lock_unlock(&self->_pendingFirstFrameLock);

        InterRemoteSampleBufferView *v = [self cameraViewForParticipant:participantId];
        [v updateFrame:pixelBuffer];
        CVPixelBufferRelease(pixelBuffer);

        NSLog(@"[CB] FIRST-FRAME-CREATE …%@", [participantId substringFromIndex:MAX(0,(NSInteger)participantId.length-5)]);

        // Do NOT touch cameraOffStates / tile.cameraOff here. Avatar-vs-video is owned
        // exclusively by the roster → snapshot → setCameraOff: path. The same frame that
        // reached us also drives roster.cameraFirstFrame, which flips camOn and emits a
        // snapshot that reveals the video. Writing cameraOff here would race that path.

        // Use non-animated layout for the first appearance so the freshly created
        // view is placed in the hierarchy; the snapshot governs its visibility.
        [self updateLayoutAnimated:NO];

        // Re-attach the local self-view preview layer's session connection.
        // When the previous participant left and the layout entered .none mode,
        // the self-view tile was detached from the view hierarchy. AVCaptureVideoPreviewLayer
        // can enter a stale/frozen state after being removed from a visible hierarchy.
        // Re-setting .session forces it to re-establish its internal sample buffer
        // connection, restoring live video. This is the same technique used by
        // refreshLocalPreviewLayout for the toggle-camera path.
        if (self.localPreviewLayer && self.localCaptureSession) {
            self.localPreviewLayer.session = self.localCaptureSession;
        }
    });
}

- (void)handleRemoteScreenShareFrame:(CVPixelBufferRef)pixelBuffer fromParticipant:(NSString *)participantId {
    InterRemoteVideoView *view = self.remoteScreenShareView;
    if (view && [self.screenShareParticipantId isEqualToString:participantId]) {
        [view updateFrame:pixelBuffer];
        return;
    }

    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.screenShareParticipantId = participantId;
        InterRemoteVideoView *v = [self screenShareView];
        [v updateFrame:pixelBuffer];
        CVPixelBufferRelease(pixelBuffer);
        [self updateLayoutAnimated:YES];
    });
}

- (void)handleRemoteTrackMuted:(NSUInteger)trackKind forParticipant:(NSString *)participantId {
    if (trackKind == InterTrackKindCamera) {
        // Camera avatar-vs-video is owned exclusively by the roster → snapshot →
        // setCameraOff: path (fed by the same didUpdateIsMuted callback via
        // roster.cameraMuted). Doing any view work here would race that owner and
        // re-introduce the frozen-frame / avatar-flicker glitch. No-op for camera.
    } else if (trackKind == InterTrackKindMicrophone) {
        self.tileViews[participantId].isMicMuted = YES;
    } else if (trackKind == InterTrackKindScreenShare) {
        if ([self.screenShareParticipantId isEqualToString:participantId]) {
            [self.remoteScreenShareView clearFrame];
        }
    }
}

- (void)handleRemoteTrackUnmuted:(NSUInteger)trackKind forParticipant:(NSString *)participantId {
    if (trackKind == InterTrackKindCamera) {
        // Owned by the roster → snapshot → setCameraOff: path. setCameraOff:NO calls
        // prepareForResume and reveals the video when camOn flips true. No-op here.
    } else if (trackKind == InterTrackKindMicrophone) {
        self.tileViews[participantId].isMicMuted = NO;
    }
}

- (void)handleRemoteTrackEnded:(NSUInteger)trackKind forParticipant:(NSString *)participantId {
    if (trackKind == InterTrackKindCamera) {
        // Presence-driven model: a camera track ending (unpublish/unsubscribe) is
        // reported to the roster via cameraEnded, which clears camOn and emits a
        // snapshot that calls setCameraOff:YES (which flushes the frame and shows the
        // avatar). Tile removal happens only on participant disconnect. No-op here so
        // we never race the snapshot owner.
    } else if (trackKind == InterTrackKindScreenShare) {
        if ([self.screenShareParticipantId isEqualToString:participantId]) {
            [self.remoteScreenShareView shutdownRenderingSynchronously];
            [self removeTileForKey:kScreenShareTileKey];
            [self.remoteScreenShareView removeFromSuperview];
            self.remoteScreenShareView = nil;
            self.screenShareParticipantId = nil;

            // If screen share was spotlighted, reset to auto
            if ([self.spotlightedTileKey isEqualToString:kScreenShareTileKey]) {
                [self updateManualSpotlightTileKey:nil];
            }
        }
    }
    [self updateLayoutAnimated:YES];
}

#pragma mark - Spotlight

- (void)spotlightTile:(NSString *)tileKey {
    [self handleTileClicked:tileKey];
}

- (void)setManualSpotlightTileKey:(NSString * _Nullable)tileKey animated:(BOOL)animated {
    [self updateManualSpotlightTileKey:tileKey];
    [self updateLayoutAnimated:animated];
}

/// Called by tile click or programmatic spotlight.
- (void)handleTileClicked:(NSString *)tileKey {
    // When the host has force-pinned tiles for all participants, block any
    // click-to-spotlight so the forced pins cannot be overridden.
    if (self.hostForcedSpotlightTileKeys.count > 0) {
        return;
    }

    if (!self.allowsManualSpotlightSelection) {
        return;
    }

    // If the clicked tile is already in the spotlight, do nothing — the user
    // can bring a different tile to spotlight by clicking it in the filmstrip.
    NSString *effectiveKey = [self effectiveSpotlightKey];
    if ([effectiveKey isEqualToString:tileKey]) {
        return;
    }

    // Pin the spotlight: the user has made an explicit choice. Cancel any
    // pending auto-revert timer and clear the saved pre-auto key so that if
    // the pin is later released the layout falls back to speaker-auto, not
    // to some stale tile from before this interaction.
    self.spotlightIsPinnedByUser = YES;
    [self.autoSpotlightRevertTimer invalidate];
    self.autoSpotlightRevertTimer = nil;
    self.preAutoSpotlightKey = nil;

    [self updateManualSpotlightTileKey:tileKey];
    [self updateLayoutAnimated:YES];
}

#pragma mark - Layout Engine

// Re-flow the entire scene whenever our own size changes (window live-resize,
// split-view drag, sidebar show/hide). Tiles are positioned with absolute frames
// and carry no autoresizing mask, so without this the grid/stage would not track
// the window. Non-animated on purpose: resize must be immediate, not lag a frame
// behind the drag. Mode-switch animations are unaffected — they animate subview
// frames, not ours, so they never trigger this hook.
- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    [super resizeSubviewsWithOldSize:oldSize];
    [self updateLayoutAnimated:NO];
}

- (void)updateLayoutAnimated:(BOOL)animated {
    InterRemoteVideoLayoutMode newMode = [self computeLayoutMode];
    self.layoutMode = newMode;

    if (animated) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = kAnimationDuration;
            context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [self applyCurrentLayoutAnimated:YES];
        } completionHandler:nil];
    } else {
        [self applyCurrentLayoutAnimated:NO];
    }

    [self updateLayoutToggleButton];

    dispatch_block_t handler = self.layoutStateChangedHandler;
    if (handler) {
        handler();
    }
}

- (InterRemoteVideoLayoutMode)computeLayoutMode {
    NSUInteger camCount = self.remoteCameraViews.count;
    BOOL hasScreenShare = (self.screenShareParticipantId != nil);

    if (hasScreenShare && camCount > 0) {
        return InterRemoteVideoLayoutModeScreenShareWithCameras;
    }
    if (hasScreenShare) {
        return InterRemoteVideoLayoutModeScreenShareOnly;
    }

    // Count the local self-view tile as an extra camera in grid/stage mode.
    //
    // Key fix: include the local self-view whenever remote participants are present
    // even if their cameras are all off (camCount == 0 but remoteParticipantCount > 0).
    // Without this, computeLayoutMode returns .none the moment a participant joins with
    // camera-off — the host's own preview disappears and the screen stays blank until
    // the remote participant turns their camera on.
    BOOL hasRemoteParticipants = (self.remoteParticipantCount > 0);
    BOOL addLocalSelf = (self.localCaptureSession != nil &&
                         (self.gridLayoutEnabled || self.preferStageLayoutForMultipleCameras) &&
                         (camCount >= 1 || hasRemoteParticipants));
    NSUInteger effectiveCamCount = camCount + (addLocalSelf ? 1 : 0);

    if (effectiveCamCount > 1) {
        if (self.preferStageLayoutForMultipleCameras) {
            return InterRemoteVideoLayoutModeScreenShareWithCameras;
        }
        return InterRemoteVideoLayoutModeMultiCamera;
    }
    if (effectiveCamCount == 1) {
        // Either 1 remote camera, or just the local self-view tile (host camera on,
        // participant present but camera off). Both render as a single full-frame tile.
        return InterRemoteVideoLayoutModeSingleCamera;
    }
    return InterRemoteVideoLayoutModeNone;
}

/// Resolves the effective spotlight key. Returns nil when no spotlight should be shown.
- (NSString *)effectiveSpotlightKey {
    NSString *key = self.spotlightedTileKey;

    // Validate that the key still references a live tile.
    if ([key isEqualToString:kScreenShareTileKey]) {
        return self.screenShareParticipantId ? key : nil;
    }
    if ([key isEqualToString:kLocalSelfTileKey]) {
        return self.localCaptureSession ? key : nil;
    }
    if (key && self.remoteCameraViews[key]) {
        return key;
    }

    // --- Auto-resolution (no valid manual spotlight) ---

    // Screen share always takes the main stage when present.
    if (self.screenShareParticipantId) {
        return kScreenShareTileKey;
    }

    // In stage (non-grid) mode, pick the best default spotlight:
    // 1. Current active speaker (most relevant person right now)
    // 2. Last active speaker (keeps the last talker on stage after they stop)
    // 3. First-joined as a last-resort fallback
    if (self.preferStageLayoutForMultipleCameras && self.cameraParticipantOrder.firstObject != nil) {
        if (_activeSpeakerIdentity.length > 0 && self.remoteCameraViews[_activeSpeakerIdentity]) {
            return _activeSpeakerIdentity;
        }
        if (self.lastActiveSpeakerIdentity.length > 0 && self.remoteCameraViews[self.lastActiveSpeakerIdentity]) {
            return self.lastActiveSpeakerIdentity;
        }
        return self.cameraParticipantOrder.firstObject;
    }

    return nil;
}

- (void)applyCurrentLayoutAnimated:(BOOL)animated {
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;

    InterRemoteVideoLayoutMode mode = self.layoutMode;

    // Detach all tiles from superview first — we'll re-parent as needed
    [self detachAllTilesFromHierarchy];
    self.filmstripScrollView.hidden = YES;
    [self.supplementalFilmstripView removeFromSuperview];

    // Finding #1 mitigation (mode-switch stale disable): only the paginated
    // grid hides tiles, and it reconciles its own per-page visibility inside
    // arrangeCameraGridInRect:. EVERY other presentation (single camera,
    // screen-share, stage+filmstrip, compact spotlight) renders ALL camera
    // tiles, so any participant left disabled by a previous grid page MUST be
    // re-enabled here — otherwise their tile stays black after a mode switch
    // (e.g. someone starts sharing while page 2 was showing). Diff-based: only
    // actual changes reach the delegate/SFU.
    if (mode != InterRemoteVideoLayoutModeMultiCamera || self.compactPreviewMode) {
        [self reconcileVisibilityToAllCameraParticipants];
    }

    if (self.compactPreviewMode) {
        [self applyCompactSpotlightLayoutAnimated:animated];
        return;
    }

    switch (mode) {
        case InterRemoteVideoLayoutModeNone:
            break;

        case InterRemoteVideoLayoutModeSingleCamera: {
            // Single camera fills the entire area (no filmstrip).
            // May be a remote camera OR the local self-view only (host camera on,
            // remote participant present but camera off).
            NSString *pid = self.cameraParticipantOrder.firstObject;
            if (pid) {
                InterRemoteSampleBufferView *camView = self.remoteCameraViews[pid];
                if (!camView) break;

                // Main full-view camera fills the area (aspect-fill, crop) — no
                // letterbox bars on the primary view (matches Zoom/Meet main tile).
                camView.aspectFill = YES;
                InterRemoteVideoTileView *tile = [self tileForKey:pid videoView:camView];
                tile.nameLabel.hidden = YES; // no label in full-view mode
                tile.layer.cornerRadius = 0;
                tile.isSpeaking = [pid isEqualToString:self.activeSpeakerIdentity];
                [self addSubview:tile positioned:NSWindowBelow relativeTo:self.participantOverlay];
                tile.hidden = NO;
                // Re-assert the authoritative camera-off state from cameraOffStates
                // (owned by the snapshot), defaulting to YES (avatar) when unknown. This
                // guarantees a camera-off remote tile renders as the avatar and never as a
                // blank video view, even if the tile's internal cameraOff drifted.
                NSNumber *camOffState = self.cameraOffStates[pid];
                [tile setCameraOff:(camOffState ? camOffState.boolValue : YES)];
                camView.hidden = tile.cameraOff;
                [self setTile:tile frame:NSMakeRect(0, 0, W, H) animated:animated];
            } else if (self.localCaptureSession) {
                // No remote cameras yet — show local self-view tile filling the area
                // so the host can see themselves while waiting for the participant's camera.
                [self setupLocalSelfTileIfNeeded];
                NSView *selfTile = self.localSelfTileView;
                if (!selfTile) break;
                [self addSubview:selfTile positioned:NSWindowBelow relativeTo:self.participantOverlay];
                selfTile.hidden = NO;
                // Main full-view self-view fills the area (aspect-fill, crop) to
                // match the single-camera remote main view above — no letterbox bars.
                self.localPreviewLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
                // The common tile's -layout sizes the preview (videoView) + name label.
                if (animated) {
                    selfTile.animator.frame = NSMakeRect(0, 0, W, H);
                } else {
                    selfTile.frame = NSMakeRect(0, 0, W, H);
                }
                // Refresh the preview layer connection so it doesn't show a frozen frame.
                if (self.localCaptureSession) {
                    self.localPreviewLayer.session = self.localCaptureSession;
                }
            }
            break;
        }

        case InterRemoteVideoLayoutModeMultiCamera: {
            // Grid layout — all cameras equally
            NSRect gridRect = NSMakeRect(0, 0, W, H);
            [self arrangeCameraGridInRect:gridRect animated:animated];
            break;
        }

        case InterRemoteVideoLayoutModeScreenShareOnly: {
            // Screen share fills the entire area (no filmstrip)
            InterRemoteVideoView *ssView = self.remoteScreenShareView;
            if (!ssView) break;

            InterRemoteVideoTileView *tile = [self tileForKey:kScreenShareTileKey videoView:ssView];
            tile.nameLabel.hidden = YES;
            tile.layer.cornerRadius = 0;
            [self addSubview:tile positioned:NSWindowBelow relativeTo:self.participantOverlay];
            tile.hidden = NO;
            ssView.hidden = NO;
            [self setTile:tile frame:NSMakeRect(0, 0, W, H) animated:animated];
            break;
        }

        case InterRemoteVideoLayoutModeScreenShareWithCameras: {
            [self applyStageAndFilmstripLayoutAnimated:animated];
            break;
        }
    }

    // Always keep the toggle button as the topmost subview so nothing
    // (tiles, filmstrip, badge) can ever render in front of it.
    if (self.layoutToggleButton) {
        [self addSubview:self.layoutToggleButton positioned:NSWindowAbove relativeTo:nil];
        [self repositionLayoutToggleButton];
    }
}

#pragma mark - Stage + Filmstrip Layout

- (void)applyCompactSpotlightLayoutAnimated:(BOOL)animated {
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;

    NSString *spotlightKey = [self effectiveSpotlightKey];
    if (spotlightKey.length == 0) {
        if (self.screenShareParticipantId) {
            spotlightKey = kScreenShareTileKey;
        } else {
            spotlightKey = self.cameraParticipantOrder.firstObject;
        }
    }

    NSView *spotlightVideoView = nil;
    if ([spotlightKey isEqualToString:kScreenShareTileKey]) {
        spotlightVideoView = self.remoteScreenShareView;
    } else if (spotlightKey.length > 0) {
        spotlightVideoView = self.remoteCameraViews[spotlightKey];
    }

    if (!spotlightVideoView) {
        return;
    }

    // Compact spotlight is a single full-area main view → aspect-fill (crop) to match
    // the stage spotlight. Screen-share keeps aspect-fit (never crop; not a sample-
    // buffer view anyway).
    if (![spotlightKey isEqualToString:kScreenShareTileKey]) {
        ((InterRemoteSampleBufferView *)spotlightVideoView).aspectFill = YES;
    }

    InterRemoteVideoTileView *tile = [self tileForKey:spotlightKey videoView:spotlightVideoView];
    tile.nameLabel.hidden = YES;
    tile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
    if (![spotlightKey isEqualToString:kScreenShareTileKey]) {
        tile.isSpeaking = [spotlightKey isEqualToString:self.activeSpeakerIdentity];
    }
    [self addSubview:tile positioned:NSWindowBelow relativeTo:self.participantOverlay];
    tile.hidden = NO;
    spotlightVideoView.hidden = NO;
    [self setTile:tile frame:NSMakeRect(0, 0, W, H) animated:animated];
}

/// Renders 2-5 host-pinned tiles in a sub-grid inside the stage area, with all
/// other participants in the filmstrip.
- (void)applyMultiPinStageLayoutAnimated:(BOOL)animated {
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;

    CGFloat filmstripW = W * kFilmstripWidthFraction;
    filmstripW = MAX(filmstripW, kFilmstripMinWidth);
    filmstripW = MIN(filmstripW, kFilmstripMaxWidth);
    CGFloat stageW = W - filmstripW;

    NSRect stageFrame = NSMakeRect(0, kFilmstripPadding,
                                   stageW - kFilmstripPadding, H - 2 * kFilmstripPadding);

    NSArray<NSString *> *pinnedKeys = self.hostForcedSpotlightTileKeys;
    NSSet<NSString *> *pinnedSet = [NSSet setWithArray:pinnedKeys];

    // Build filmstrip: every tile NOT in the pinned set.
    NSMutableArray<NSString *> *filmstripKeys = [NSMutableArray array];
    if (self.screenShareParticipantId && ![pinnedSet containsObject:kScreenShareTileKey]) {
        [filmstripKeys addObject:kScreenShareTileKey];
    }
    for (NSString *pid in self.cameraParticipantOrder) {
        if (![pinnedSet containsObject:pid]) [filmstripKeys addObject:pid];
    }
    if (self.localCaptureSession && ![pinnedSet containsObject:kLocalSelfTileKey]) {
        [self setupLocalSelfTileIfNeeded];
        if (self.localSelfTileView) [filmstripKeys addObject:kLocalSelfTileKey];
    }

    // --- Sub-grid of pinned tiles in the main stage ---
    NSUInteger count = pinnedKeys.count;
    NSUInteger cols, rows;
    [self gridDimensionsForCount:count cols:&cols rows:&rows];

    CGFloat kPinGap = [InterDesignTokens callTilePinGap];
    CGFloat pinTileW = (stageFrame.size.width  - kPinGap * (cols + 1)) / cols;
    CGFloat pinTileH = (stageFrame.size.height - kPinGap * (rows + 1)) / rows;

    for (NSUInteger i = 0; i < count; i++) {
        NSString *key = pinnedKeys[i];
        NSUInteger col = i % cols;
        NSUInteger row = i / cols;
        CGFloat x = stageFrame.origin.x + kPinGap + col * (pinTileW + kPinGap);
        CGFloat y = stageFrame.origin.y + stageFrame.size.height
                    - kPinGap - (row + 1) * pinTileH - row * kPinGap;
        NSRect tileFrame = NSMakeRect(x, y, pinTileW, pinTileH);

        InterRemoteSampleBufferView *videoView = self.remoteCameraViews[key];
        if (!videoView) continue;
        videoView.aspectFill = NO; // pinned sub-grid behaves like the grid: aspect-fit
        InterRemoteVideoTileView *tile = [self tileForKey:key videoView:videoView];
        tile.nameLabel.hidden = NO;
        tile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
        tile.isSpeaking = [key isEqualToString:self.activeSpeakerIdentity];

        // Set the correct frame BEFORE adding to the hierarchy.
        tile.frame = tileFrame;

        // Also pre-size the videoView explicitly so the Metal drawable is updated
        // to the correct dimensions before the display link fires. Without this,
        // a tile that was previously in the filmstrip (small frame) keeps its
        // filmstrip-sized metalLayer.frame / drawableSize until the deferred
        // layout pass runs on the main thread — causing the Metal layer to appear
        // as a tiny rectangle in the corner of the larger stage tile while the
        // rest of the tile shows black.
        videoView.frame = NSMakeRect(0, 0, pinTileW, pinTileH);

        [self addSubview:tile positioned:NSWindowBelow relativeTo:self.filmstripScrollView];
        tile.hidden = NO;
        videoView.hidden = NO;

        // Force a synchronous layout of the tile subtree so InterRemoteVideoView.layout()
        // runs NOW (updating metalLayer.frame and metalLayer.drawableSize) before the
        // CVDisplayLink fires on its background thread. This prevents the one-or-more-
        // frame black-tile window that would otherwise occur while the layout is deferred.
        [tile setNeedsLayout:YES];
        [tile layoutSubtreeIfNeeded];

        // If animated, fade the tile in rather than animating the frame.
        // Frame animation from an old (filmstrip) coordinate causes the Metal
        // drawable to resize mid-flight and can produce black frames.
        if (animated) {
            tile.alphaValue = 0.0;
            [tile.animator setAlphaValue:1.0];
        }

        [self notifyDimensionsChange:CGSizeMake(1280, 720) forParticipant:key];
    }

    // --- Filmstrip ---
    if (filmstripKeys.count == 0) {
        self.filmstripScrollView.hidden = YES;
        return;
    }
    self.filmstripScrollView.hidden = NO;
    NSRect filmstripFrame = NSMakeRect(stageW, 0, filmstripW, H);
    if (animated) { self.filmstripScrollView.animator.frame = filmstripFrame; }
    else          { self.filmstripScrollView.frame = filmstripFrame; }

    for (NSView *sub in [self.filmstripContentView.subviews copy]) [sub removeFromSuperview];

    CGFloat tileW = filmstripW - 2 * kFilmstripPadding;
    CGFloat tileH = tileW * 9.0 / 16.0;
    NSUInteger itemCount = filmstripKeys.count;
    CGFloat totalH = itemCount * tileH
                     + (MAX(itemCount, 1) - 1) * kFilmstripTileGap
                     + 2 * kFilmstripPadding;
    totalH = MAX(totalH, H);
    self.filmstripContentView.frame = NSMakeRect(0, 0, filmstripW, totalH);

    for (NSUInteger i = 0; i < filmstripKeys.count; i++) {
        NSString *key = filmstripKeys[i];
        CGFloat y = totalH - kFilmstripPadding - (i + 1) * tileH - i * kFilmstripTileGap;
        NSRect tileFrame = NSMakeRect(kFilmstripPadding, y, tileW, tileH);

        if ([key isEqualToString:kLocalSelfTileKey]) {
            NSView *selfTile = self.localSelfTileView;
            if (!selfTile) continue;
            selfTile.hidden = NO;
            [self.filmstripContentView addSubview:selfTile];
            if (animated) { selfTile.animator.frame = tileFrame; }
            else          { selfTile.frame = tileFrame; }
            continue;
        }

        NSView *videoView = [key isEqualToString:kScreenShareTileKey]
                                          ? self.remoteScreenShareView
                                          : self.remoteCameraViews[key];
        if (!videoView) continue;

        if (![key isEqualToString:kScreenShareTileKey]) {
            ((InterRemoteSampleBufferView *)videoView).aspectFill = NO; // filmstrip thumbnail: aspect-fit
        }

        InterRemoteVideoTileView *tile = [self tileForKey:key videoView:videoView];
        tile.nameLabel.hidden = NO;
        tile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
        tile.hidden = NO;
        videoView.hidden = NO;
        if (![key isEqualToString:kScreenShareTileKey]) {
            tile.isSpeaking = [key isEqualToString:self.activeSpeakerIdentity];
        }
        [self.filmstripContentView addSubview:tile];
        if (animated) { tile.animator.frame = tileFrame; }
        else          { tile.frame = tileFrame; }
        if (![key isEqualToString:kScreenShareTileKey]) {
            [self notifyDimensionsChange:CGSizeMake(480, 270) forParticipant:key];
        }
    }
}

- (void)applyStageAndFilmstripLayoutAnimated:(BOOL)animated {
    // 2+ pinned tiles need their own sub-grid stage rendering.
    if (self.hostForcedSpotlightTileKeys.count > 1) {
        [self applyMultiPinStageLayoutAnimated:animated];
        return;
    }

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;

    // Compute filmstrip width
    CGFloat filmstripW = W * kFilmstripWidthFraction;
    filmstripW = MAX(filmstripW, kFilmstripMinWidth);
    filmstripW = MIN(filmstripW, kFilmstripMaxWidth);

    CGFloat stageW = W - filmstripW;

    // --- Determine spotlight and filmstrip tile keys ---
    NSString *spotlightKey = [self effectiveSpotlightKey];
    NSMutableArray<NSString *> *filmstripKeys = [NSMutableArray array];

    // Screen share tile
    if (self.screenShareParticipantId) {
        if (![kScreenShareTileKey isEqualToString:spotlightKey]) {
            [filmstripKeys addObject:kScreenShareTileKey];
        }
    }

    // Camera tiles
    for (NSString *pid in self.cameraParticipantOrder) {
        if (![pid isEqualToString:spotlightKey]) {
            [filmstripKeys addObject:pid];
        }
    }

    // Local self-view goes in the filmstrip unless it is the current spotlight.
    BOOL selfIsSpotlight = [kLocalSelfTileKey isEqualToString:spotlightKey];
    if (self.localCaptureSession && !selfIsSpotlight) {
        [self setupLocalSelfTileIfNeeded];
        if (self.localSelfTileView) {
            [filmstripKeys addObject:kLocalSelfTileKey];
        }
    }

    // --- Main stage ---
    NSRect stageFrame = NSMakeRect(0, kFilmstripPadding,
                                   stageW - kFilmstripPadding, H - 2 * kFilmstripPadding);

    if (selfIsSpotlight) {
        // Local self-view in the main stage.
        [self setupLocalSelfTileIfNeeded];
        NSView *selfTile = self.localSelfTileView;
        if (selfTile) {
            // Spotlight self-view fills the stage (aspect-fill) to match the remote
            // spotlight below — no letterbox bars on the primary stage view.
            self.localPreviewLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
            [self addSubview:selfTile positioned:NSWindowBelow relativeTo:self.filmstripScrollView];
            selfTile.hidden = NO;
            if (animated) {
                selfTile.animator.frame = stageFrame;
            } else {
                selfTile.frame = stageFrame;
            }
        }
    } else {
        NSView *spotlightVideoView = nil;
        if ([spotlightKey isEqualToString:kScreenShareTileKey]) {
            spotlightVideoView = self.remoteScreenShareView;
        } else if (spotlightKey) {
            spotlightVideoView = self.remoteCameraViews[spotlightKey];
        }

        if (spotlightVideoView) {
            // Spotlight (main stage) camera fills the area (aspect-fill, crop) — no
            // letterbox bars on the primary view. Screen-share must never crop, so it
            // keeps aspect-fit (it is not an InterRemoteSampleBufferView anyway).
            if (![spotlightKey isEqualToString:kScreenShareTileKey]) {
                ((InterRemoteSampleBufferView *)spotlightVideoView).aspectFill = YES;
            }
            InterRemoteVideoTileView *stageTile = [self tileForKey:spotlightKey videoView:spotlightVideoView];
            stageTile.nameLabel.hidden = NO;
            stageTile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
            if (![spotlightKey isEqualToString:kScreenShareTileKey]) {
                stageTile.isSpeaking = [spotlightKey isEqualToString:self.activeSpeakerIdentity];
            }
            [self addSubview:stageTile positioned:NSWindowBelow relativeTo:self.filmstripScrollView];
            stageTile.hidden = NO;
            spotlightVideoView.hidden = NO;

            [self setTile:stageTile frame:stageFrame animated:animated];

            // Phase 7.3.4: Request high-res for spotlighted view
            if (![spotlightKey isEqualToString:kScreenShareTileKey]) {
                [self notifyDimensionsChange:CGSizeMake(1280, 720) forParticipant:spotlightKey];
            }
        }
    }

    // --- Filmstrip ---
    if (filmstripKeys.count == 0) {
        self.filmstripScrollView.hidden = YES;
        return;
    }

    self.filmstripScrollView.hidden = NO;
    NSRect filmstripFrame = NSMakeRect(stageW, 0, filmstripW, H);
    if (animated) {
        self.filmstripScrollView.animator.frame = filmstripFrame;
    } else {
        self.filmstripScrollView.frame = filmstripFrame;
    }

    // Remove old subviews from filmstrip content
    for (NSView *sub in [self.filmstripContentView.subviews copy]) {
        [sub removeFromSuperview];
    }

    BOOL hasSupplementalFilmstripView = (self.supplementalFilmstripView != nil);
    CGFloat tileW = filmstripW - 2 * kFilmstripPadding;
    CGFloat tileH = tileW * 9.0 / 16.0;  // 16:9 aspect
    NSUInteger itemCount = filmstripKeys.count + (hasSupplementalFilmstripView ? 1 : 0);
    CGFloat totalH = itemCount * tileH + (MAX(itemCount, 1) - 1) * kFilmstripTileGap + 2 * kFilmstripPadding;
    totalH = MAX(totalH, H);

    self.filmstripContentView.frame = NSMakeRect(0, 0, filmstripW, totalH);

    NSUInteger itemIndex = 0;
    if (hasSupplementalFilmstripView) {
        NSView *supplementalView = self.supplementalFilmstripView;
        CGFloat y = totalH - kFilmstripPadding - (itemIndex + 1) * tileH - itemIndex * kFilmstripTileGap;
        NSRect supplementalFrame = NSMakeRect(kFilmstripPadding, y, tileW, tileH);
        supplementalView.hidden = NO;
        [self.filmstripContentView addSubview:supplementalView];
        if (animated) {
            supplementalView.animator.frame = supplementalFrame;
        } else {
            supplementalView.frame = supplementalFrame;
        }
        itemIndex += 1;
    }

    // Stack tiles top-to-bottom. NSView y=0 is bottom, so we invert.
    for (NSUInteger i = 0; i < filmstripKeys.count; i++) {
        NSString *key = filmstripKeys[i];
        NSUInteger visualIndex = itemIndex + i;
        CGFloat y = totalH - kFilmstripPadding - (visualIndex + 1) * tileH - visualIndex * kFilmstripTileGap;
        NSRect tileFrame = NSMakeRect(kFilmstripPadding, y, tileW, tileH);

        // --- Local self-view tile ---
        if ([key isEqualToString:kLocalSelfTileKey]) {
            NSView *selfTile = self.localSelfTileView;
            if (!selfTile) continue;
            selfTile.hidden = NO;
            // Filmstrip thumbnail: aspect-fit. Reset here in case this same preview
            // layer was just the spotlight self-view (which uses aspect-fill).
            self.localPreviewLayer.videoGravity = AVLayerVideoGravityResizeAspect;
            // The common tile's -layout sizes the preview (videoView) + name label.
            [self.filmstripContentView addSubview:selfTile];
            if (animated) {
                selfTile.animator.frame = tileFrame;
            } else {
                selfTile.frame = tileFrame;
            }
            continue;
        }

        // --- Remote camera / screen share tile ---
        NSView *videoView = nil;
        if ([key isEqualToString:kScreenShareTileKey]) {
            videoView = self.remoteScreenShareView;
        } else {
            videoView = self.remoteCameraViews[key];
        }
        if (!videoView) continue;

        // Filmstrip thumbnail: aspect-fit. Reset here because the shared remote view
        // may carry aspect-fill from having just been the spotlight (which crops).
        if (![key isEqualToString:kScreenShareTileKey]) {
            ((InterRemoteSampleBufferView *)videoView).aspectFill = NO;
        }

        InterRemoteVideoTileView *tile = [self tileForKey:key videoView:videoView];
        tile.nameLabel.hidden = NO;
        tile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
        tile.hidden = NO;
        videoView.hidden = NO;

        // Apply active speaker highlight in filmstrip tiles too
        if (![key isEqualToString:kScreenShareTileKey]) {
            tile.isSpeaking = [key isEqualToString:self.activeSpeakerIdentity];
        }

        [self.filmstripContentView addSubview:tile];
        if (animated) {
            tile.animator.frame = tileFrame;
        } else {
            tile.frame = tileFrame;
        }

        // Phase 7.3.4: Request reduced-res for filmstrip tiles.
        // 480×270 matches a typical WebRTC simulcast medium-low tier and avoids
        // requesting 320×180 which can cause the SFU to stall frame delivery
        // while switching to the lowest simulcast layer.
        if (![key isEqualToString:kScreenShareTileKey]) {
            [self notifyDimensionsChange:CGSizeMake(480, 270) forParticipant:key];
        }
    }
}

#pragma mark - Camera Grid (Phase 7: Adaptive + Paginated)

/// Compute optimal grid dimensions for a given participant count.
/// 1 → 1×1, 2 → 2×1, 3-4 → 2×2, 5-6 → 3×2, 7-9 → 3×3,
/// 10-12 → 4×3, 13-16 → 4×4, 17-20 → 5×4, 21-25 → 5×5.
- (void)gridDimensionsForCount:(NSUInteger)count cols:(NSUInteger *)outCols rows:(NSUInteger *)outRows {
    NSUInteger cols, rows;
    if (count <= 1) {
        cols = 1; rows = 1;
    } else if (count <= 2) {
        cols = 2; rows = 1;
    } else if (count <= 4) {
        cols = 2; rows = 2;
    } else if (count <= 6) {
        cols = 3; rows = 2;
    } else if (count <= 9) {
        cols = 3; rows = 3;
    } else if (count <= 12) {
        cols = 4; rows = 3;
    } else if (count <= 16) {
        cols = 4; rows = 4;
    } else if (count <= 20) {
        cols = 5; rows = 4;
    } else {
        cols = 5; rows = 5;
    }
    *outCols = cols;
    *outRows = rows;
}

- (NSUInteger)totalGridPages {
    NSUInteger count = self.cameraParticipantOrder.count;
    if (count <= self.maxTilesPerPage) return 1;
    return (count + self.maxTilesPerPage - 1) / self.maxTilesPerPage;
}

- (void)nextGridPage {
    NSUInteger total = self.totalGridPages;
    if (total <= 1) return;
    self.currentGridPage = (self.currentGridPage + 1) % total;
    [self updateLayoutAnimated:YES];
}

- (void)previousGridPage {
    NSUInteger total = self.totalGridPages;
    if (total <= 1) return;
    if (self.currentGridPage == 0) {
        self.currentGridPage = total - 1;
    } else {
        self.currentGridPage -= 1;
    }
    [self updateLayoutAnimated:YES];
}

- (void)goToGridPage:(NSUInteger)page {
    NSUInteger total = self.totalGridPages;
    if (total <= 1) {
        self.currentGridPage = 0;
        return;
    }
    self.currentGridPage = MIN(page, total - 1);
    [self updateLayoutAnimated:YES];
}

- (void)arrangeCameraGridInRect:(NSRect)rect animated:(BOOL)animated {
    // Build the participant list. In grid mode, append the local self-view tile last.
    NSMutableArray<NSString *> *allParticipants = [self.cameraParticipantOrder mutableCopy];
    BOOL includeLocalSelf = (self.gridLayoutEnabled && self.localCaptureSession != nil);
    if (includeLocalSelf) {
        [allParticipants addObject:kLocalSelfTileKey];
    }

    NSUInteger totalCount = allParticipants.count;
    if (totalCount == 0) return;

    NSUInteger maxPerPage = self.maxTilesPerPage;
    BOOL isPaginated = (totalCount > maxPerPage);
    NSUInteger pages = isPaginated ? (totalCount + maxPerPage - 1) / maxPerPage : 1;

    // Clamp current page to valid range
    if (self.currentGridPage >= pages) {
        self.currentGridPage = (pages > 0) ? pages - 1 : 0;
    }

    // Determine which participants are on the current page
    NSUInteger startIdx = self.currentGridPage * maxPerPage;
    NSUInteger endIdx = MIN(startIdx + maxPerPage, totalCount);
    NSArray<NSString *> *pageParticipants = [allParticipants subarrayWithRange:NSMakeRange(startIdx, endIdx - startIdx)];
    NSUInteger count = pageParticipants.count;

    // Phase 7.3.3: Track visibility changes for paged-out remote participants
    NSMutableSet<NSString *> *newVisibleSet = [NSMutableSet set];
    for (NSString *pid in pageParticipants) {
        if (![pid isEqualToString:kLocalSelfTileKey]) [newVisibleSet addObject:pid];
    }
    [self notifyVisibilityChangesFrom:self.visibleParticipantIds to:newVisibleSet];
    self.visibleParticipantIds = newVisibleSet;

    // Finding #9: a participant who JOINS while a hidden page is showing is in
    // neither diff set, so without this they would never receive a disable and
    // would keep streaming at full rate while invisible. Emit a one-shot
    // disable on their first off-page encounter (everSeen guards re-emission).
    id<InterRemoteVideoLayoutManagerDelegate> visibilityDelegate = self.layoutDelegate;
    for (NSString *pid in allParticipants) {
        if ([pid isEqualToString:kLocalSelfTileKey]) continue;
        if ([self.everSeenByVisibilityIds containsObject:pid]) continue;
        [self.everSeenByVisibilityIds addObject:pid];
        if (![newVisibleSet containsObject:pid] &&
            [visibilityDelegate respondsToSelector:@selector(layoutManager:didChangeVisibility:forParticipant:source:)]) {
            [visibilityDelegate layoutManager:self didChangeVisibility:NO forParticipant:pid source:0 /* camera */];
        }
    }

    // Reserve space for page indicator if paginated
    NSRect gridRect = rect;
    if (isPaginated) {
        gridRect.size.height -= (kPageIndicatorHeight + kPageIndicatorPadding);
        gridRect.origin.y += (kPageIndicatorHeight + kPageIndicatorPadding);
        [self updatePageIndicatorInRect:rect pageIndex:self.currentGridPage totalPages:pages];
    } else {
        self.pageIndicatorBar.hidden = YES;
    }

    // Phase 7.3.1: Dynamic grid dimensions
    NSUInteger cols, rows;
    [self gridDimensionsForCount:count cols:&cols rows:&rows];

    CGFloat gap = [InterDesignTokens callTileGap];
    CGFloat totalGapW = (cols > 0) ? (cols - 1) * gap : 0;
    CGFloat totalGapH = (rows > 0) ? (rows - 1) * gap : 0;
    CGFloat cellW = (gridRect.size.width - totalGapW) / MAX(cols, 1);
    CGFloat cellH = (gridRect.size.height - totalGapH) / MAX(rows, 1);

    // Check if the last row is incomplete
    BOOL lastRowIncomplete = (count > 0) && (count % cols != 0);
    NSUInteger lastRowCount = lastRowIncomplete ? (count % cols) : cols;
    NSUInteger lastRow = (count > 0) ? ((count - 1) / cols) : 0;

    // Phase 7.3.4: Determine quality based on tile count
    CGSize qualityDimensions;
    if (count <= 4) {
        qualityDimensions = CGSizeMake(1280, 720);
    } else if (count <= 9) {
        qualityDimensions = CGSizeMake(640, 360);
    } else if (count <= 16) {
        qualityDimensions = CGSizeMake(480, 270);
    } else {
        qualityDimensions = CGSizeMake(320, 180);
    }

    for (NSUInteger i = 0; i < count; i++) {
        NSString *pid = pageParticipants[i];

        // --- Compute frame (common for all tile types) ---
        NSUInteger col = i % cols;
        NSUInteger row = i / cols;

        CGFloat x, y;
        y = gridRect.origin.y + (rows - 1 - row) * (cellH + gap);

        if (row == lastRow && lastRowIncomplete) {
            CGFloat lastRowTotalW = lastRowCount * cellW + (lastRowCount - 1) * gap;
            CGFloat offsetX = (gridRect.size.width - lastRowTotalW) / 2.0;
            x = gridRect.origin.x + offsetX + col * (cellW + gap);
        } else {
            x = gridRect.origin.x + col * (cellW + gap);
        }

        NSRect frame = NSMakeRect(x, y, cellW, cellH);

        // --- Local self-view tile ---
        if ([pid isEqualToString:kLocalSelfTileKey]) {
            [self setupLocalSelfTileIfNeeded];
            NSView *selfTile = self.localSelfTileView;
            if (!selfTile) continue;

            // Grid thumbnail: aspect-fit. Reset here in case this same preview layer
            // was just the single-camera/spotlight self-view (which uses aspect-fill).
            self.localPreviewLayer.videoGravity = AVLayerVideoGravityResizeAspect;

            [self addSubview:selfTile positioned:NSWindowBelow relativeTo:self.participantOverlay];
            selfTile.hidden = NO;

            // The common tile's -layout sizes the preview (videoView) + name label.
            if (animated) {
                selfTile.animator.frame = frame;
            } else {
                selfTile.frame = frame;
            }
            continue;
        }

        // --- Remote camera tile ---
        InterRemoteSampleBufferView *view = self.remoteCameraViews[pid];
        if (!view) {
            NSLog(@"[CB] GRID-SKIP …%@", [pid substringFromIndex:MAX(0,(NSInteger)pid.length-5)]);
            continue;
        }

        view.aspectFill = NO; // aspect-fit: downscale 2x keeps compression artifacts invisible
        InterRemoteVideoTileView *tile = [self tileForKey:pid videoView:view];
        tile.nameLabel.hidden = NO;
        tile.layer.cornerRadius = [InterDesignTokens callTileCornerRadius];
        [self addSubview:tile positioned:NSWindowBelow relativeTo:self.participantOverlay];
        tile.hidden = NO;
        // Re-assert the authoritative camera-off state from cameraOffStates (owned by
        // the snapshot), defaulting to YES (avatar) when unknown. This guarantees a
        // camera-off remote tile renders as the avatar and never as a blank video view
        // — the fix for the host tile going blank on the participant's first camera
        // publish, where a layout pass could recreate the host tile with no known state.
        NSNumber *camOffState = self.cameraOffStates[pid];
        [tile setCameraOff:(camOffState ? camOffState.boolValue : YES)];
        view.hidden = tile.cameraOff;

        tile.isSpeaking = [pid isEqualToString:self.activeSpeakerIdentity];

        [self setTile:tile frame:frame animated:animated];
        [self notifyDimensionsChange:qualityDimensions forParticipant:pid];
    }
}

#pragma mark - Page Indicator

- (void)updatePageIndicatorInRect:(NSRect)containerRect pageIndex:(NSUInteger)page totalPages:(NSUInteger)total {
    self.pageIndicatorBar.hidden = NO;

    CGFloat barW = 180.0;
    CGFloat barH = kPageIndicatorHeight;
    CGFloat barX = (containerRect.size.width - barW) / 2.0;
    CGFloat barY = containerRect.origin.y + kPageIndicatorPadding;
    self.pageIndicatorBar.frame = NSMakeRect(barX, barY, barW, barH);

    // Layout: [◀] [Page X of Y] [▶]
    CGFloat btnW = 30.0;
    self.pageLeftButton.frame = NSMakeRect(4, 2, btnW, barH - 4);
    self.pageRightButton.frame = NSMakeRect(barW - btnW - 4, 2, btnW, barH - 4);
    self.pageLabel.frame = NSMakeRect(btnW + 4, 0, barW - 2 * (btnW + 8), barH);
    self.pageLabel.stringValue = [NSString stringWithFormat:@"Page %lu of %lu",
                                  (unsigned long)(page + 1), (unsigned long)total];

    self.pageLeftButton.enabled = (total > 1);
    self.pageRightButton.enabled = (total > 1);
}

#pragma mark - Visibility & Quality Notifications [Phase 7]

/// Notify delegate about participants that became visible or hidden due to pagination.
- (void)notifyVisibilityChangesFrom:(NSMutableSet<NSString *> *)oldSet to:(NSMutableSet<NSString *> *)newSet {
    id<InterRemoteVideoLayoutManagerDelegate> delegate = self.layoutDelegate;
    if (!delegate) return;

    // Participants that were visible but are now hidden
    for (NSString *pid in oldSet) {
        if (![newSet containsObject:pid]) {
            if ([delegate respondsToSelector:@selector(layoutManager:didChangeVisibility:forParticipant:source:)]) {
                [delegate layoutManager:self didChangeVisibility:NO forParticipant:pid source:0 /* camera */];
            }
        }
    }

    // Participants that were hidden but are now visible
    for (NSString *pid in newSet) {
        if (![oldSet containsObject:pid]) {
            if ([delegate respondsToSelector:@selector(layoutManager:didChangeVisibility:forParticipant:source:)]) {
                [delegate layoutManager:self didChangeVisibility:YES forParticipant:pid source:0 /* camera */];
            }
        }
    }
}

/// Finding #1 mitigation: mark every camera participant visible, emitting
/// diff-only enable events for any that a previous grid page had disabled.
/// Called by every non-grid layout pass — those presentations render all
/// tiles, so "all visible" is the authoritative state. Enabling is always the
/// safe direction: worst case is bandwidth, never a black tile.
- (void)reconcileVisibilityToAllCameraParticipants {
    NSMutableSet<NSString *> *allVisible = [NSMutableSet setWithArray:self.cameraParticipantOrder];
    // Everyone is rendered (and therefore enabled) in non-grid modes; mark them
    // seen so the grid's Finding-#9 one-shot never re-fires for them.
    [self.everSeenByVisibilityIds unionSet:allVisible];
    if ([allVisible isEqualToSet:self.visibleParticipantIds]) return;
    [self notifyVisibilityChangesFrom:self.visibleParticipantIds to:allVisible];
    self.visibleParticipantIds = allVisible;
}

/// Notify delegate of preferred render dimensions for a participant's camera track.
- (void)notifyDimensionsChange:(CGSize)dimensions forParticipant:(NSString *)participantId {
    id<InterRemoteVideoLayoutManagerDelegate> delegate = self.layoutDelegate;
    if (!delegate) return;
    if ([delegate respondsToSelector:@selector(layoutManager:didRequestDimensions:forParticipant:source:)]) {
        [delegate layoutManager:self didRequestDimensions:dimensions forParticipant:participantId source:0 /* camera */];
    }
}

#pragma mark - Tile Helpers

- (void)setTile:(InterRemoteVideoTileView *)tile frame:(NSRect)frame animated:(BOOL)animated {
    if (animated) {
        tile.animator.frame = frame;
    } else {
        tile.frame = frame;
    }
}

/// Remove all tiles from their current superview without destroying them.
- (void)detachAllTilesFromHierarchy {
    for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
        [tile removeFromSuperview];
        tile.hidden = YES;
    }
    if (self.localSelfTileView) {
        [self.localSelfTileView removeFromSuperview];
        self.localSelfTileView.hidden = YES;
    }
}

#pragma mark - Resize

- (void)setFrame:(NSRect)frame {
    [super setFrame:frame];
    [self applyCurrentLayoutAnimated:NO];
    [self updateParticipantCountBadge];
    [self repositionLayoutToggleButton];
}

#pragma mark - Keyboard Navigation (Phase 7)

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    // Arrow keys for grid page navigation
    if (self.totalGridPages > 1 && self.layoutMode == InterRemoteVideoLayoutModeMultiCamera) {
        if (event.keyCode == 123) { // Left arrow
            [self previousGridPage];
            return;
        } else if (event.keyCode == 124) { // Right arrow
            [self nextGridPage];
            return;
        }
    }
    [super keyDown:event];
}

#pragma mark - Teardown

- (void)teardown {
    // Remove all tiles
    for (InterRemoteVideoTileView *tile in self.tileViews.allValues) {
        [tile removeFromSuperview];
    }
    [self.tileViews removeAllObjects];

    // Clean camera state
    for (InterRemoteSampleBufferView *view in self.remoteCameraViews.allValues) {
        [view shutdownRendering];
        [view removeFromSuperview];
    }
    [self.remoteCameraViews removeAllObjects];
    [self.cameraParticipantOrder removeAllObjects];
    [self.participantDisplayNames removeAllObjects];

    // Clean screen share state
    [self.remoteScreenShareView shutdownRenderingSynchronously];
    [self.remoteScreenShareView removeFromSuperview];
    self.remoteScreenShareView = nil;
    self.screenShareParticipantId = nil;
    [self updateManualSpotlightTileKey:nil];

    // Clean filmstrip
    for (NSView *sub in [self.filmstripContentView.subviews copy]) {
        [sub removeFromSuperview];
    }
    self.filmstripScrollView.hidden = YES;

    // Phase 7: Clean recycling pool and pagination state
    for (InterRemoteVideoView *recycled in self.recycledVideoViews) {
        [recycled shutdownRenderingSynchronously];
    }
    [self.recycledVideoViews removeAllObjects];
    [self.visibleParticipantIds removeAllObjects];
    [self.everSeenByVisibilityIds removeAllObjects];
    self.currentGridPage = 0;
    self.pageIndicatorBar.hidden = YES;
    [self.autoSpotlightRevertTimer invalidate];
    self.autoSpotlightRevertTimer = nil;
    self.preAutoSpotlightKey = nil;
    self.lastActiveSpeakerIdentity = nil;
    self.spotlightIsPinnedByUser = NO;

    self.participantOverlay.hidden = YES;
    self.layoutMode = InterRemoteVideoLayoutModeNone;
}

#pragma mark - Active Speaker Highlight

- (void)setActiveSpeakerIdentity:(NSString *)activeSpeakerIdentity {
    if ([_activeSpeakerIdentity isEqualToString:activeSpeakerIdentity]) {
        return;
    }

    NSString *previousSpeaker = _activeSpeakerIdentity;
    _activeSpeakerIdentity = [activeSpeakerIdentity copy];

    // Track last active speaker so the stage spotlight fallback keeps the most
    // recently speaking participant on stage (not just insertion-order first).
    if (previousSpeaker.length > 0) {
        self.lastActiveSpeakerIdentity = previousSpeaker;
    }

    // Remove highlight from previous speaker's tile
    if (previousSpeaker.length > 0) {
        InterRemoteVideoTileView *oldTile = self.tileViews[previousSpeaker];
        if (oldTile) {
            oldTile.isSpeaking = NO;
        }
    }

    // Add highlight to new speaker's tile
    if (_activeSpeakerIdentity.length > 0) {
        InterRemoteVideoTileView *newTile = self.tileViews[_activeSpeakerIdentity];
        if (newTile) {
            newTile.isSpeaking = YES;
        }
    }

    // Phase 7.4.2: Auto-spotlight active speaker in stage+filmstrip mode.
    // Skipped when the user has manually pinned a tile — their explicit choice
    // always takes priority over the automatic speaker-follow behaviour.
    if (self.autoSpotlightActiveSpeaker &&
        !self.spotlightIsPinnedByUser &&
        (self.layoutMode == InterRemoteVideoLayoutModeScreenShareWithCameras ||
         (self.layoutMode == InterRemoteVideoLayoutModeMultiCamera && self.preferStageLayoutForMultipleCameras))) {

        // Cancel any pending revert timer
        [self.autoSpotlightRevertTimer invalidate];
        self.autoSpotlightRevertTimer = nil;

        if (_activeSpeakerIdentity.length > 0 && self.remoteCameraViews[_activeSpeakerIdentity]) {
            // Save current spotlight for later restoration (only if not already in auto mode)
            if (!self.preAutoSpotlightKey) {
                self.preAutoSpotlightKey = self.spotlightedTileKey;
            }
            self.spotlightedTileKey = _activeSpeakerIdentity;
            [self updateLayoutAnimated:YES];
        } else if (_activeSpeakerIdentity.length == 0 && self.preAutoSpotlightKey) {
            // Speaker stopped — start 3s timer before reverting to previous spotlight
            self.autoSpotlightRevertTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                                             target:self
                                                                           selector:@selector(revertAutoSpotlight)
                                                                           userInfo:nil
                                                                            repeats:NO];
        }
    }
}

/// Revert auto-spotlight back to the previous spotlight key after timeout. [Phase 7.4.2]
- (void)revertAutoSpotlight {
    self.autoSpotlightRevertTimer = nil;
    if (self.preAutoSpotlightKey) {
        self.spotlightedTileKey = self.preAutoSpotlightKey;
        self.preAutoSpotlightKey = nil;
        [self updateLayoutAnimated:YES];
    }
}

#pragma mark - Participant Count Badge

- (void)setRemoteParticipantCount:(NSUInteger)remoteParticipantCount {
    BOOL changed = (_remoteParticipantCount != remoteParticipantCount);
    _remoteParticipantCount = remoteParticipantCount;
    [self updateParticipantCountBadge];
    // Re-evaluate the toggle: participant count affects whether the call has
    // enough people to make a layout switch meaningful, even before video
    // frames have arrived from all participants.
    [self updateLayoutToggleButton];
    // Re-run layout: computeLayoutMode now uses remoteParticipantCount to decide
    // whether to show the local self-view tile (host camera on, participant camera off).
    // Without this, the host's self-view only appears after the participant's first frame
    // arrives — a multi-second blank screen when "mute camera on join" is set.
    if (changed) {
        [self updateLayoutAnimated:NO];
    }
}

- (void)updateParticipantCountBadge {
    // Show badge for any multi-person call (2+ total, i.e. 1+ remote).
    NSUInteger count = self.remoteParticipantCount;
    if (count < 1) {
        self.participantCountBadge.hidden = YES;
        return;
    }

    // +1 for the local participant.
    NSUInteger totalCount = count + 1;
    self.participantCountBadge.stringValue = [NSString stringWithFormat:@" 👥 %lu ", (unsigned long)totalCount];
    self.participantCountBadge.hidden = NO;

    [self.participantCountBadge sizeToFit];
    NSSize badgeSize = self.participantCountBadge.frame.size;
    badgeSize.width  = MAX(badgeSize.width + 8, 44);
    badgeSize.height = MAX(badgeSize.height, 22);

    // Position top-LEFT so it never overlaps the toggle button (top-right area).
    // In stage mode the filmstrip is on the right, so top-left is always clear.
    CGFloat x = 12;
    CGFloat y = self.bounds.size.height - badgeSize.height - 12;
    self.participantCountBadge.frame = NSMakeRect(x, y, badgeSize.width, badgeSize.height);

    // Ensure badge is below the toggle button in z-order.
    if (self.layoutToggleButton) {
        [self addSubview:self.participantCountBadge
              positioned:NSWindowBelow
              relativeTo:self.layoutToggleButton];
    }
}

#pragma mark - Spotlight State

- (void)updateManualSpotlightTileKey:(NSString * _Nullable)tileKey {
    BOOL unchanged = ((self.spotlightedTileKey == nil && tileKey == nil) ||
                      [self.spotlightedTileKey isEqualToString:tileKey]);
    if (unchanged) {
        return;
    }

    self.spotlightedTileKey = [tileKey copy];

    void (^handler)(NSString * _Nullable) = self.spotlightSelectionChangedHandler;
    if (handler) {
        handler(self.spotlightedTileKey);
    }
}

- (void)setAllowsManualSpotlightSelection:(BOOL)allowsManualSpotlightSelection {
    if (_allowsManualSpotlightSelection == allowsManualSpotlightSelection) {
        return;
    }

    _allowsManualSpotlightSelection = allowsManualSpotlightSelection;
    if (!allowsManualSpotlightSelection && self.spotlightedTileKey != nil) {
        // Disabling manual spotlight should also clear any previously selected
        // tile so future layout is purely automatic.
        [self updateManualSpotlightTileKey:nil];
        [self updateLayoutAnimated:NO];
    }
}

- (void)setCompactPreviewMode:(BOOL)compactPreviewMode {
    if (_compactPreviewMode == compactPreviewMode) {
        return;
    }

    _compactPreviewMode = compactPreviewMode;

    // Compact preview mode is a presentation-only concern. As soon as the
    // container changes between full remote stage and secure-tool-owned stage,
    // the layout manager must rebuild its hierarchy immediately so stale nested
    // filmstrip geometry never remains visible.
    [self updateLayoutAnimated:NO];
}

- (void)setSupplementalFilmstripView:(NSView *)supplementalFilmstripView {
    if (_supplementalFilmstripView == supplementalFilmstripView) {
        return;
    }

    [_supplementalFilmstripView removeFromSuperview];
    _supplementalFilmstripView = supplementalFilmstripView;
    [self updateLayoutAnimated:NO];
}

@end
