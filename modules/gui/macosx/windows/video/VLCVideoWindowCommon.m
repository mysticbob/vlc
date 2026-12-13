/*****************************************************************************
 * Windows.m: MacOS X interface module
 *****************************************************************************
 * Copyright (C) 2012-2019 VLC authors and VideoLAN
 *
 * Authors: Felix Paul Kühne <fkuehne -at- videolan -dot- org>
 *          David Fuhrmann <david dot fuhrmann at googlemail dot com>
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston MA 02110-1301, USA.
 *****************************************************************************/

#import "VLCVideoWindowCommon.h"

#import "extensions/NSAnimationContext+VLCAdditions.h"
#import "extensions/NSScreen+VLCAdditions.h"
#import "extensions/NSString+Helpers.h"

#import "library/VLCLibraryWindow.h"
#import "library/VLCInputItem.h"

#import "main/CompatibilityFixes.h"
#import "main/VLCMain.h"

#import "playqueue/VLCPlayQueueController.h"
#import "playqueue/VLCPlayerController.h"

#import "windows/video/VLCMainVideoViewController.h"
#import "windows/video/VLCVideoOutputProvider.h"
#import "windows/video/VLCVoutView.h"

#import <vlc_configuration.h>

const CGFloat VLCVideoWindowCommonMinimalHeight = 70.;
NSString *VLCVideoWindowShouldShowFullscreenController = @"VLCVideoWindowShouldShowFullscreenController";
NSString *VLCVideoWindowDidEnterFullscreen = @"VLCVideoWindowDidEnterFullscreen";
NSString *VLCWindowShouldShowController = @"VLCWindowShouldShowController";

/*****************************************************************************
 * VLCVideoWindowCommon
 *
 *  Common code for main window, detached window and extra video window
 *****************************************************************************/

@interface VLCVideoWindowCommon()
{
    // variables for fullscreen handling
    VLCVideoWindowCommon *o_current_video_window;
    VLCWindow       * o_fullscreen_window;
    NSViewAnimation * o_fullscreen_anim1;
    NSViewAnimation * o_fullscreen_anim2;
    NSView          * o_temp_view;

    NSInteger i_originalLevel;

    BOOL b_video_view_was_hidden;

    BOOL _preFullScreenVideoViewLibraryControlsDisplayed;

    BOOL _desiredNativeFullscreen;
    BOOL _nativeFullscreenToggleQueued;
    BOOL _awaitingNativeFullscreenTransition;
    NSUInteger _nativeFullscreenFailureCount;
    BOOL _exitingNativeFullscreenForPlaybackEnd;
    BOOL _movableByWindowBackgroundBeforeFullscreen;
    NSWindowCollectionBehavior _collectionBehaviorBeforeNativeFullscreen;
}

- (void)hasBecomeFullscreen;
- (void)hasEndedFullscreen;

@end

@implementation VLCVideoWindowCommon

#pragma mark -
#pragma mark Init

- (id)initWithContentRect:(NSRect)contentRect styleMask:(NSWindowStyleMask)styleMask
                  backing:(NSBackingStoreType)backingType defer:(BOOL)flag
{
    self = [super initWithContentRect:contentRect styleMask:styleMask
                              backing:backingType defer:flag];

    if (self) {
        [self setup];
    }

    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)awakeFromNib
{
    [super awakeFromNib];
    [self setup];
}

- (void)setup
{
    if (_videoViewController == nil) {
        _videoViewController = [[VLCMainVideoViewController alloc] init];
    }

    self.delegate = self;

    NSNotificationCenter *notificationCenter = NSNotificationCenter.defaultCenter;
    [notificationCenter addObserver:self
                           selector:@selector(mediaMetadataChanged:)
                               name:VLCPlayerMetadataChangedForCurrentMedia
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(mediaMetadataChanged:)
                               name:VLCPlayerCurrentMediaItemChanged
                             object:nil];

    /* we want to be moveable regardless of our style */
    [self setMovableByWindowBackground:YES];
    [self setCanBecomeKeyWindow:YES];

    o_temp_view = [[NSView alloc] init];
    [o_temp_view setAutoresizingMask:NSViewHeightSizable | NSViewWidthSizable];

    _playerController = VLCMain.sharedInstance.playQueueController.playerController;

    [self mediaMetadataChanged:nil];

    [self applyCollectionBehaviorForFloatingOnTop:NO];
}

- (void)mediaMetadataChanged:(NSNotification *)aNotification
{
    VLCPlayQueueController * const playQueueController = VLCMain.sharedInstance.playQueueController;
    VLCInputItem * const inputItem = [playQueueController currentlyPlayingInputItem];
    if (inputItem == NULL || _playerController.playerState == VLC_PLAYER_STATE_STOPPED) {
        [self setTitle:_NS("VLC media player")];
        self.representedURL = nil;
        return;
    }

    NSString * const title = inputItem.title;
    NSString * const nowPlaying = inputItem.nowPlaying;
    if (nowPlaying) {
        [self setTitle:[NSString stringWithFormat:@"%@ — %@", title, nowPlaying]];
    } else {
        [self setTitle:title];
    }

    self.representedURL = [NSURL URLWithString:inputItem.MRL];
    
    if (self.hasActiveVideo && !self.isVisible && !self.playerController.currentMediaIsAudioOnly && self.playerController.videoTracksEnabled) {
        [self makeKeyAndOrderFront:self];
    }
}

- (void)setTitle:(NSString *)title
{
    if (!title || [title length] < 1)
        return;

    [super setTitle: title];
}

# pragma mark -
# pragma mark Window level handling

- (vout_thread_t *)voutThread
{
    return _videoViewController.voutView.voutThread;
}

- (BOOL)canSetWindowLevel
{
    return !var_InheritBool(getIntf(), "video-wallpaper") && self.level >= NSNormalWindowLevel;
}

- (void)setWindowLevel:(NSInteger)i_state
{
    if (self.fullscreen || _inFullscreenTransition || _awaitingNativeFullscreenTransition || !self.canSetWindowLevel)
        return;

    [self setLevel:i_state];
    // Save it for restore if the window is minimized.
    i_originalLevel = i_state;
}

- (void)applyCollectionBehaviorForFloatingOnTop:(BOOL)floating
{
    NSWindowCollectionBehavior behavior;
    if (floating) {
        // make sure float on top can join all spaces, including full-screen ones
        behavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                   NSWindowCollectionBehaviorIgnoresCycle |
                   NSWindowCollectionBehaviorTransient |
                   NSWindowCollectionBehaviorFullScreenAuxiliary;
        if (@available(macOS 13.0, *)) {
            behavior |= NSWindowCollectionBehaviorCanJoinAllApplications;
        }
    } else if (var_InheritBool(getIntf(), "macosx-nativefullscreenmode")) {
        behavior = NSWindowCollectionBehaviorFullScreenPrimary;
    } else {
        // Disable native fullscreen entirely when non-native fullscreen mode is active
        behavior = NSWindowCollectionBehaviorFullScreenNone;
    }
    self.collectionBehavior = behavior;
}

- (void)restoreWindowLevelAfterFullscreen
{
    VLCVideoOutputProvider * const provider = VLCMain.sharedInstance.voutProvider;
    vout_thread_t * const p_vout = [self voutThread];
    BOOL floating = NO;
    if (p_vout) {
        floating = _deferredFullscreenWindowLevel ?
            _deferredFullscreenWindowLevel.integerValue == NSStatusWindowLevel :
            var_GetBool(p_vout, "video-on-top");
        vout_Release(p_vout);
    }
    _deferredFullscreenWindowLevel = nil;

    if (floating && self.canSetWindowLevel) {
        [provider setWindowLevel:NSStatusWindowLevel forVideoWindow:self];
    } else {
        [self applyCollectionBehaviorForFloatingOnTop:NO];
        // The idle library window resumes following the other floating windows.
        if (!self.hasActiveVideo && self == VLCMain.sharedInstance.libraryWindow &&
            (i_originalLevel == NSNormalWindowLevel || i_originalLevel == NSStatusWindowLevel)) {
            [provider updateWindowLevelForHelperWindows:NSNormalWindowLevel];
        } else {
            // With no float request, restore the prior non-floating level.
            self.level = i_originalLevel == NSStatusWindowLevel ? NSNormalWindowLevel : i_originalLevel;
        }
    }
}

- (void)windowWillMiniaturize:(NSNotification *)notification
{
    // Set level to normal as a workaround for Mavericks bug causing window
    // to vanish from screen, see radar://15473716
    i_originalLevel = [self level];
    [self setLevel: NSNormalWindowLevel];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification
{
    [self setLevel: i_originalLevel];
}

#pragma mark -
#pragma mark Lion native fullscreen handling

- (void)synchronizeFullscreenState:(BOOL)fullscreen
{
    vout_thread_t * const p_vout = [self voutThread];
    if (p_vout) {
        // The vout callback issues requests. Here we report the window's state.
        var_Change(p_vout, "fullscreen", VLC_VAR_SETVALUE, (vlc_value_t){ .b_bool = fullscreen });
        vout_Release(p_vout);
    }
    [_playerController fullscreenChanged:fullscreen];
}

- (void)prepareForNativeFullscreenEntry
{
    i_originalLevel = self.level;
    _collectionBehaviorBeforeNativeFullscreen = self.collectionBehavior;
    [self applyCollectionBehaviorForFloatingOnTop:NO];
    self.level = NSNormalWindowLevel;
}

- (void)restoreAfterUnstartedNativeFullscreenEntry
{
    self.collectionBehavior = _collectionBehaviorBeforeNativeFullscreen;
    self.level = i_originalLevel;
}

- (void)queueNativeFullscreenTransition
{
    if (_nativeFullscreenToggleQueued || _awaitingNativeFullscreenTransition || _inFullscreenTransition ||
        _desiredNativeFullscreen == self.isInNativeFullscreen || _nativeFullscreenFailureCount >= 2)
        return;

    _nativeFullscreenToggleQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_nativeFullscreenToggleQueued = NO;
        if (self->_inFullscreenTransition || self->_nativeFullscreenFailureCount >= 2)
            return;

        const BOOL fullscreen = self->_desiredNativeFullscreen;
        if (fullscreen == self.isInNativeFullscreen)
            return;

        // A detached window can stay open after its vout is removed for an end screen.
        VLCMain * const main = VLCMain.sharedInstance;
        if (!self.hasActiveVideo && self != main.libraryWindow &&
            ![main.voutProvider.voutWindows.allValues containsObject:self])
            return;

        self->_awaitingNativeFullscreenTransition = YES;
        if (fullscreen)
            [self prepareForNativeFullscreenEntry];

        [self toggleFullScreen:nil];

        // The delegate consumes the pending attempt when AppKit starts or rejects it.
        if (self->_awaitingNativeFullscreenTransition) {
            self->_awaitingNativeFullscreenTransition = NO;
            self->_exitingNativeFullscreenForPlaybackEnd = NO;
            if (fullscreen)
                [self restoreAfterUnstartedNativeFullscreenEntry];
            const BOOL actualFullscreen = self.isInNativeFullscreen;
            self->_desiredNativeFullscreen = actualFullscreen;
            self.fullscreen = actualFullscreen;
            [self synchronizeFullscreenState:actualFullscreen];
            msg_Warn(getIntf(), "AppKit did not start the native fullscreen transition");
        }
    });
}

- (void)requestNativeFullscreen:(BOOL)fullscreen
{
    _exitingNativeFullscreenForPlaybackEnd = NO;
    _desiredNativeFullscreen = fullscreen;
    _nativeFullscreenFailureCount = 0;
    if (fullscreen && !self.isInNativeFullscreen && !_inFullscreenTransition)
        _windowShouldExitFullscreenWhenFinished = self.hasActiveVideo;
    [self queueNativeFullscreenTransition];
}

- (void)requestNativeFullscreenExitForPlaybackEnd
{
    [self requestNativeFullscreen:NO];
    _exitingNativeFullscreenForPlaybackEnd = self.isInNativeFullscreen || _inFullscreenTransition;
}

- (void)beginNativeFullscreenTransition:(BOOL)fullscreen
{
    // AppKit can start a transition itself, for example from the titlebar button.
    if (!_awaitingNativeFullscreenTransition) {
        _desiredNativeFullscreen = fullscreen;
        _nativeFullscreenFailureCount = 0;
        _exitingNativeFullscreenForPlaybackEnd = NO;
    }
    _awaitingNativeFullscreenTransition = NO;
    _inFullscreenTransition = YES;
}

- (void)reconcileNativeFullscreenAfterFailure:(BOOL)failed
{
    if (failed && _desiredNativeFullscreen != self.isInNativeFullscreen) {
        // Try once more for this request. A new request resets the failure count.
        _nativeFullscreenFailureCount++;
    } else {
        _nativeFullscreenFailureCount = 0;
    }
    if (failed && (_nativeFullscreenFailureCount == 0 || _nativeFullscreenFailureCount >= 2))
        _exitingNativeFullscreenForPlaybackEnd = NO;
    [self queueNativeFullscreenTransition];
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification
{
    const BOOL prepared = _awaitingNativeFullscreenTransition;
    [self beginNativeFullscreenTransition:YES];
    if (!prepared)
        [self prepareForNativeFullscreenEntry];

    _windowShouldExitFullscreenWhenFinished = self.hasActiveVideo;
    [VLCMain.sharedInstance.voutProvider releaseStatusLevelForFullscreenTransition:self];

    _movableByWindowBackgroundBeforeFullscreen = self.movableByWindowBackground;
    self.movableByWindowBackground = NO;
    [self synchronizeFullscreenState:YES];
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification
{
    // Indeed, we somehow can have an "inactive" fullscreen (but a visible window!).
    // But this creates some problems when leaving fs over remote intfs, so activate app here.
    [NSApp activateIgnoringOtherApps:YES];

    [self setFullscreen: YES];
    _awaitingNativeFullscreenTransition = NO;
    _inFullscreenTransition = NO;
    [VLCMain.sharedInstance.voutProvider updateKeyboardBacklightForNativeFullscreen];
    [self synchronizeFullscreenState:YES];

    if ([self hasActiveVideo]) {
        NSNotificationCenter *notificationCenter = NSNotificationCenter.defaultCenter;
        if (![_videoViewController.view isHidden]) {
            [notificationCenter postNotificationName:VLCVideoWindowShouldShowFullscreenController object:self];
        }
    }

    for (__kindof NSView *view in [_videoViewController.view subviews]) {
        if ([view respondsToSelector:@selector(reshape)])
            [view reshape];
    }
    [self reconcileNativeFullscreenAfterFailure:NO];
}

- (void)windowWillExitFullScreen:(NSNotification *)notification
{
    [self beginNativeFullscreenTransition:NO];
    [self setFullscreen: NO];
    // An exit on playback end preserves the player's preference for the next video.
    if (!_exitingNativeFullscreenForPlaybackEnd || self.hasActiveVideo)
        [self synchronizeFullscreenState:NO];

    [NSCursor setHiddenUntilMouseMoves:NO];
    self.movableByWindowBackground = _movableByWindowBackgroundBeforeFullscreen;
}

- (void)windowDidExitFullScreen:(NSNotification *)notification
{
    _awaitingNativeFullscreenTransition = NO;
    _inFullscreenTransition = NO;
    self.fullscreen = NO;
    [VLCMain.sharedInstance.voutProvider updateKeyboardBacklightForNativeFullscreen];
    [self restoreWindowLevelAfterFullscreen];
    if (!_exitingNativeFullscreenForPlaybackEnd || self.hasActiveVideo)
        [self synchronizeFullscreenState:NO];
    _exitingNativeFullscreenForPlaybackEnd = NO;
    [self reconcileNativeFullscreenAfterFailure:NO];
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)window
{
    const BOOL transitionStarted = _inFullscreenTransition;
    const BOOL entryPrepared = _awaitingNativeFullscreenTransition;
    _awaitingNativeFullscreenTransition = NO;
    _inFullscreenTransition = NO;

    const BOOL fullscreen = self.isInNativeFullscreen;
    self.fullscreen = fullscreen;
    if (!fullscreen) {
        if (transitionStarted) {
            self.movableByWindowBackground = _movableByWindowBackgroundBeforeFullscreen;
            [self restoreWindowLevelAfterFullscreen];
        } else if (entryPrepared) {
            [self restoreAfterUnstartedNativeFullscreenEntry];
        }
    }
    [self synchronizeFullscreenState:fullscreen];
    [self reconcileNativeFullscreenAfterFailure:YES];
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)window
{
    _awaitingNativeFullscreenTransition = NO;
    _inFullscreenTransition = NO;

    const BOOL fullscreen = self.isInNativeFullscreen;
    self.fullscreen = fullscreen;
    if (fullscreen) {
        self.movableByWindowBackground = NO;
    } else {
        [self restoreWindowLevelAfterFullscreen];
    }
    [self synchronizeFullscreenState:fullscreen];
    [self reconcileNativeFullscreenAfterFailure:YES];
}

#pragma mark -
#pragma mark Fullscreen Logic

- (void)enterFullscreenWithAnimation:(BOOL)b_animation
{
    NSMutableDictionary *dict1, *dict2;
    NSScreen *screen;
    NSRect screen_rect;
    NSRect rect;
    BOOL blackout_other_displays = var_InheritBool(getIntf(), "macosx-black");

    screen = [NSScreen screenWithDisplayID:(CGDirectDisplayID)var_InheritInteger(getIntf(), "macosx-vdev")];

    if (!screen) {
        msg_Dbg(getIntf(), "chosen screen isn't present, using current screen for fullscreen mode");
        screen = [self screen];
    }
    if (!screen) {
        msg_Dbg(getIntf(), "Using deepest screen");
        screen = [NSScreen deepestScreen];
    }

    screen_rect = [screen frame];

    if (blackout_other_displays)
        [screen blackoutOtherScreens];

    /* Only create the o_fullscreen_window if we are not in the middle of the zooming animation */
    if (!o_fullscreen_window) {
        // Demote the window before animating and preserve its video-on-top preference.
        i_originalLevel = self.level;
        _inFullscreenTransition = YES;
        [self applyCollectionBehaviorForFloatingOnTop:NO];
        self.level = NSNormalWindowLevel;
        [VLCMain.sharedInstance.voutProvider releaseStatusLevelForFullscreenTransition:self];

        /* We can't change the styleMask of an already created NSWindow, so we create another window, and do eye catching stuff */

        rect = [[_videoViewController.view superview] convertRect: [_videoViewController.view frame] toView: nil]; /* Convert to Window base coord */
        rect.origin.x += [self frame].origin.x;
        rect.origin.y += [self frame].origin.y;
        o_fullscreen_window = [[VLCWindow alloc] initWithContentRect:rect styleMask: NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        [o_fullscreen_window setBackgroundColor: [NSColor blackColor]];
        [o_fullscreen_window setCanBecomeKeyWindow: YES];
        [o_fullscreen_window setCanBecomeMainWindow: YES];
        [o_fullscreen_window setHasActiveVideo: YES];
        [o_fullscreen_window setFullscreen: YES];
        [o_fullscreen_window setAcceptsMouseMovedEvents:YES];

        /* Make sure video view gets visible in case the play queue was visible before */
        b_video_view_was_hidden = [_videoViewController.view isHidden];
        [_videoViewController.view setHidden: NO];
        _videoViewController.view.translatesAutoresizingMaskIntoConstraints = YES;
        _preFullScreenVideoViewLibraryControlsDisplayed = _videoViewController.displayLibraryControls;
        _videoViewController.displayLibraryControls = NO;

        if (!b_animation) {
            /* We don't animate if we are not visible, instead we
             * simply fade the display */
            CGDisplayFadeReservationToken token;

            if (blackout_other_displays) {
                CGAcquireDisplayFadeReservation(kCGMaxDisplayReservationInterval, &token);
                CGDisplayFade(token, 0.5, kCGDisplayBlendNormal, kCGDisplayBlendSolidColor, 0, 0, 0, YES);
            }

            [NSAnimationContext beginGrouping];
            [[_videoViewController.view superview] replaceSubview:_videoViewController.view with:o_temp_view];
            [o_temp_view setFrame:[_videoViewController.view frame]];
            [[o_fullscreen_window contentView] addSubview:_videoViewController.view];
            [_videoViewController.view setFrame: [[o_fullscreen_window contentView] frame]];
            [_videoViewController.view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
            [NSAnimationContext endGrouping];

            [screen setFullscreenPresentationOptions];

            [o_fullscreen_window setFrame:screen_rect display:YES animate:NO];

            [o_fullscreen_window orderFront:self animate:YES];

            [o_fullscreen_window setLevel:NSNormalWindowLevel];

            if (blackout_other_displays) {
                CGDisplayFade(token, 0.3, kCGDisplayBlendSolidColor, kCGDisplayBlendNormal, 0, 0, 0, NO);
                CGReleaseDisplayFadeReservation(token);
            }

            /* Will release the lock */
            [self hasBecomeFullscreen];

            return;
        }

        /* Make sure we don't see the _videoView disappearing of the screen during this operation */
        [NSAnimationContext beginGrouping];
        [[_videoViewController.view superview] replaceSubview:_videoViewController.view with:o_temp_view];
        [o_temp_view setFrame:[_videoViewController.view frame]];
        [[o_fullscreen_window contentView] addSubview:_videoViewController.view];
        [_videoViewController.view setFrame: [[o_fullscreen_window contentView] frame]];
        [_videoViewController.view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];

        [o_fullscreen_window makeKeyAndOrderFront:self];
        [NSAnimationContext endGrouping];
    }

    /* We are in fullscreen (and no animation is running) */
    if ([self fullscreen]) {
        /* Make sure we are hidden */
        [self orderOut: self];

        return;
    }

    if (o_fullscreen_anim1) {
        [o_fullscreen_anim1 stopAnimation];
    }
    if (o_fullscreen_anim2) {
        [o_fullscreen_anim2 stopAnimation];
    }

    [screen setFullscreenPresentationOptions];

    dict1 = [[NSMutableDictionary alloc] initWithCapacity:2];
    dict2 = [[NSMutableDictionary alloc] initWithCapacity:3];

    [dict1 setObject:self forKey:NSViewAnimationTargetKey];
    [dict1 setObject:NSViewAnimationFadeOutEffect forKey:NSViewAnimationEffectKey];

    [dict2 setObject:o_fullscreen_window forKey:NSViewAnimationTargetKey];
    [dict2 setObject:[NSValue valueWithRect:[o_fullscreen_window frame]] forKey:NSViewAnimationStartFrameKey];
    [dict2 setObject:[NSValue valueWithRect:screen_rect] forKey:NSViewAnimationEndFrameKey];

    /* Strategy with NSAnimation allocation:
     - Keep at most 2 animation at a time
     - leaveFullscreen/enterFullscreen are the only responsible for releasing and alloc-ing
     */
    o_fullscreen_anim1 = [[NSViewAnimation alloc] initWithViewAnimations:[NSArray arrayWithObject:dict1]];
    o_fullscreen_anim2 = [[NSViewAnimation alloc] initWithViewAnimations:[NSArray arrayWithObject:dict2]];

    [o_fullscreen_anim1 setAnimationBlockingMode: NSAnimationNonblocking];
    [o_fullscreen_anim1 setDuration: 0.3];
    [o_fullscreen_anim1 setFrameRate: 30];
    [o_fullscreen_anim2 setAnimationBlockingMode: NSAnimationNonblocking];
    [o_fullscreen_anim2 setDuration: 0.2];
    [o_fullscreen_anim2 setFrameRate: 30];

    [o_fullscreen_anim2 setDelegate: self];
    [o_fullscreen_anim2 startWhenAnimation: o_fullscreen_anim1 reachesProgress: 1.0];

    [o_fullscreen_anim1 startAnimation];
    /* fullscreenAnimation will be unlocked when animation ends */
}

- (void)hasBecomeFullscreen
{
    if ([[_videoViewController.view subviews] count] > 0)
        [o_fullscreen_window makeFirstResponder: [[_videoViewController.view subviews] firstObject]];

    [o_fullscreen_window makeKeyWindow];
    [o_fullscreen_window setAcceptsMouseMovedEvents: YES];

    NSNotificationCenter *notificationCenter = NSNotificationCenter.defaultCenter;
    [notificationCenter postNotificationName:VLCVideoWindowDidEnterFullscreen object:self];
    [notificationCenter postNotificationName:VLCVideoWindowShouldShowFullscreenController object:self];

    if ([self isVisible])
        [self orderOut: self];

    [self setFullscreen:YES];
    _inFullscreenTransition = NO;
    if (self.hasActiveVideo)
        [self synchronizeFullscreenState:YES];
}

- (void)leaveFullscreenWithAnimation:(BOOL)b_animation
{
    NSMutableDictionary *dict1, *dict2;
    NSRect frame;
    BOOL blackout_other_displays = var_InheritBool(getIntf(), "macosx-black");

    /* We always try to do so */
    [NSScreen unblackoutScreens];

    [[_videoViewController.view window] makeKeyAndOrderFront: nil];

    /* Don't do anything if o_fullscreen_window is already closed */
    if (!o_fullscreen_window) {
        return;
    }

    [[o_fullscreen_window screen] setNonFullscreenPresentationOptions];

    if (o_fullscreen_anim1) {
        [o_fullscreen_anim1 stopAnimation];
        o_fullscreen_anim1 = nil;
    }
    if (o_fullscreen_anim2) {
        [o_fullscreen_anim2 stopAnimation];
        o_fullscreen_anim2 = nil;
    }

    _inFullscreenTransition = YES;
    [self setFullscreen:NO];

    if (!b_animation) {
        /* We don't animate if we are not visible, instead we
         * simply fade the display */
        CGDisplayFadeReservationToken token;

        if (blackout_other_displays) {
            CGAcquireDisplayFadeReservation(kCGMaxDisplayReservationInterval, &token);
            CGDisplayFade(token, 0.3, kCGDisplayBlendNormal, kCGDisplayBlendSolidColor, 0, 0, 0, YES);
        }

        [self setAlphaValue:1.0];
        [self orderFront: self];

        /* Will release the lock */
        [self hasEndedFullscreen];

        if (blackout_other_displays) {
            CGDisplayFade(token, 0.5, kCGDisplayBlendSolidColor, kCGDisplayBlendNormal, 0, 0, 0, NO);
            CGReleaseDisplayFadeReservation(token);
        }

        return;
    }

    [self setAlphaValue: 0.0];
    [self orderFront: self];
    [[_videoViewController.view window] orderFront: self];

    frame = [[o_temp_view superview] convertRect: [o_temp_view frame] toView: nil]; /* Convert to Window base coord */
    frame.origin.x += [self frame].origin.x;
    frame.origin.y += [self frame].origin.y;

    dict2 = [[NSMutableDictionary alloc] initWithCapacity:2];
    [dict2 setObject:self forKey:NSViewAnimationTargetKey];
    [dict2 setObject:NSViewAnimationFadeInEffect forKey:NSViewAnimationEffectKey];

    o_fullscreen_anim2 = [[NSViewAnimation alloc] initWithViewAnimations:[NSArray arrayWithObject:dict2]];

    [o_fullscreen_anim2 setAnimationBlockingMode: NSAnimationNonblocking];
    [o_fullscreen_anim2 setDuration: 0.3];
    [o_fullscreen_anim2 setFrameRate: 30];

    [o_fullscreen_anim2 setDelegate: self];

    dict1 = [[NSMutableDictionary alloc] initWithCapacity:3];

    [dict1 setObject:o_fullscreen_window forKey:NSViewAnimationTargetKey];
    [dict1 setObject:[NSValue valueWithRect:[o_fullscreen_window frame]] forKey:NSViewAnimationStartFrameKey];
    [dict1 setObject:[NSValue valueWithRect:frame] forKey:NSViewAnimationEndFrameKey];

    o_fullscreen_anim1 = [[NSViewAnimation alloc] initWithViewAnimations:[NSArray arrayWithObject:dict1]];

    [o_fullscreen_anim1 setAnimationBlockingMode: NSAnimationNonblocking];
    [o_fullscreen_anim1 setDuration: 0.2];
    [o_fullscreen_anim1 setFrameRate: 30];
    [o_fullscreen_anim2 startWhenAnimation: o_fullscreen_anim1 reachesProgress: 1.0];

    /* Make sure o_fullscreen_window is the frontmost window */
    [o_fullscreen_window orderFront: self];

    [o_fullscreen_anim1 startAnimation];
    /* fullscreenAnimation will be unlocked when animation ends */
}

- (void)hasEndedFullscreen
{
    /* This function is private and should be only triggered at the end of the fullscreen change animation */
    /* Make sure we don't see the _videoView disappearing of the screen during this operation */
    [NSAnimationContext beginGrouping];
    [_videoViewController.view removeFromSuperviewWithoutNeedingDisplay];
    [[o_temp_view superview] replaceSubview:o_temp_view with:_videoViewController.view];
    // TODO Replace tmpView by an existing view (e.g. middle view)
    // TODO Use constraints for fullscreen window, reinstate constraints once the video view is added to the main window again
    [_videoViewController.view setFrame:[o_temp_view frame]];
    if ([[_videoViewController.view subviews] count] > 0)
        [self makeFirstResponder: [[_videoViewController.view subviews] firstObject]];

    [_videoViewController.view setHidden: b_video_view_was_hidden];
    _videoViewController.displayLibraryControls = _preFullScreenVideoViewLibraryControlsDisplayed;

    [self makeKeyAndOrderFront:self];

    [o_fullscreen_window orderOut: self];
    [NSAnimationContext endGrouping];

    o_fullscreen_window = nil;

    [self setAlphaValue: config_GetFloat("macosx-opaqueness")];

    _inFullscreenTransition = NO;
    [self restoreWindowLevelAfterFullscreen];
    if (self.hasActiveVideo)
        [self synchronizeFullscreenState:NO];
}

- (void)animationDidEnd:(NSAnimation*)animation
{
    NSArray *viewAnimations;
    if ([animation currentValue] < 1.0)
        return;

    /* Fullscreen ended or started (we are a delegate only for leaveFullscreen's/enterFullscren's anim2) */
    viewAnimations = [o_fullscreen_anim2 viewAnimations];
    if ([viewAnimations count] >=1 &&
        [[[viewAnimations firstObject] objectForKey: NSViewAnimationEffectKey] isEqualToString:NSViewAnimationFadeInEffect]) {
        /* Fullscreen ended */
        [self hasEndedFullscreen];
    } else {
    /* Fullscreen started */
        [self hasBecomeFullscreen];
    }
}

- (BOOL)windowShouldClose:(NSWindow *)sender
{
    if (!self.playerController.currentMediaIsAudioOnly && self.playerController.playerState == VLC_PLAYER_STATE_PLAYING) {
        [self.playerController pause];
    }
    return YES;
}

@end
