//
//  SEBController.m
//  Safe Exam Browser
//
//  Created by Daniel R. Schneider on 29.04.10.
//  Copyright (c) 2010-2026 Daniel R. Schneider, ETH Zurich, IT Services,
//  based on the original idea of Safe Exam Browser 
//  by Stefan Schneider, University of Giessen
//  Project concept: Thomas Piendl, Daniel R. Schneider, 
//  Dirk Bauer, Kai Reuter, Tobias Halbherr, Karsten Burger, Marco Lehre, 
//  Brigitte Schmucki, Oliver Rahs. French localization: Nicolas Dunand
//
//  ``The contents of this file are subject to the Mozilla Public License
//  Version 2.0 (the "License"); you may not use this file except in
//  compliance with the License. You may obtain a copy of the License at
//  http://www.mozilla.org/MPL/
//  
//  Software distributed under the License is distributed on an "AS IS"
//  basis, WITHOUT WARRANTY OF ANY KIND, either express or implied. See the
//  License for the specific language governing rights and limitations
//  under the License.
//  
//  The Original Code is Safe Exam Browser for Mac OS X.
//  
//  The Initial Developer of the Original Code is Daniel R. Schneider.
//  Portions created by Daniel R. Schneider are Copyright 
//  (c) 2010-2026 Daniel R. Schneider, ETH Zurich, IT Services,
//  based on the original idea of Safe Exam Browser
//  by Stefan Schneider, University of Giessen. All Rights Reserved.
//  
//  Contributor(s): ______________________________________.
//

#include <Carbon/Carbon.h>
#import "SEBController.h"

#import <IOKit/pwr_mgt/IOPMLib.h>
@import CoreWLAN;
@import CoreLocation;

#include <ctype.h>
#include <stdlib.h>
#include <stdio.h>

#include <mach/mach_port.h>
#include <mach/mach_interface.h>
#include <mach/mach_init.h>
#include <mach/message.h>

#import <sys/sysctl.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>

#import <objc/runtime.h>

#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOMessage.h>

#include <signal.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <libproc.h>
#include <assert.h>
#include <sys/sysctl.h>
#include <CoreGraphics/CGDirectDisplay.h>
#import "CGSPrivate.h"

#import "PrefsBrowserViewController.h"
#import "SEBBrowserController.h"
#import "SEBURLFilter.h"

#import "RNDecryptor.h"
#import "SEBKeychainManager.h"
#import "SEBCryptor.h"
#import "SEBCertServices.h"
#import "NSData+NSDataZIPExtension.h"
#import "NSScreen+SEBScreen.h"
#import "NSWindow+SEBWindow.h"
#import "SEBConfigFileManager.h"
#import "SEBAllowedSEBVersions.h"
#import "NSRunningApplication+SEB.h"
#import "ProcessManager.h"

#import "SEBDockItemMenu.h"
#import "SEBGoToDockButton.h"

#import "SEBWindowSizeValueTransformer.h"
#import "BoolValueTransformer.h"
#import "IsEmptyCollectionValueTransformer.h"
#import "NSTextFieldNilToEmptyStringTransformer.h"
#import "NSColorValueTransformer.h"

#include <SystemConfiguration/SystemConfiguration.h>

#import "SEBUIUserDefaultsController.h"


@interface NSArray (ProcessArray)

- (NSArray *)containsProcessObject: (NSString *)processName;

@end

@implementation NSArray (ProcessArray)

- (NSArray *)containsProcessObject: (NSString *)processName
{
    NSPredicate *filterProcessName = [NSPredicate predicateWithFormat:@"name ==[cd] %@ ", processName];
    NSArray *foundProcesses = [self filteredArrayUsingPredicate:filterProcessName];
    return foundProcesses.count > 0 ? foundProcesses : nil;
}

@end


io_connect_t  root_port; // a reference to the Root Power Domain IOService

void MySleepCallBack(void * refCon, io_service_t service, natural_t messageType, void * messageArgument);
bool insideMatrix(void);


#pragma mark -

@interface SEBController () <CLLocationManagerDelegate>
@property (strong, nonatomic) CLLocationManager *locationManager;
@property (assign) BOOL waitingForLocationAuth;
// YES while the initial startup Location Services request is being resolved from the first
// authoritative -locationManagerDidChangeAuthorization: callback (rather than the unreliable
// synchronous -authorizationStatus read, which reports NotDetermined on macOS 11 even when
// access is already granted).
@property (assign) BOOL resolvingInitialLocationAuth;
@property (strong, nonatomic) dispatch_source_t locationAuthPollSource;
// Called once the user has resolved the Location Services prompt/wait dialog
// (granted, denied or skipped), to resume the exam-session start.
@property (nonatomic, copy) void (^locationAuthContinuation)(void);

// YES while the classic (non-AAC) kiosk mode has been temporarily downgraded to
// "allow switching to third-party apps" so a permission dialog (Full Disk Access /
// Location Services) and the System Settings pane it points to can be shown in the
// foreground. Owns the restore back to strict kiosk mode and prevents double
// relaxing/restoring across the Full Disk Access "Retry" recursion.
@property (assign) BOOL relaxedKioskForPermissionDialog;
// Number of times the Full Disk Access dialog has been shown and retried without the grant
// becoming effective. After the first unsuccessful retry the dialog escalates to report the
// actual database-access error (see -conditionallyInitSEBProcessesCheckedWithCallback:selector:),
// instead of repeating the misleading "Full Disk Access is not granted" message indefinitely.
@property (assign) NSInteger fullDiskAccessRetryCount;
// Signature of the screen configuration (display IDs + frames) at the time -adjustScreenLocking:
// last did its work. Used to ignore NSApplicationDidChangeScreenParametersNotification that report
// an unchanged configuration: macOS posts these spuriously (e.g. WebKit reinitializing its GPU/
// display context on a page reload), and acting on them rebuilds the covering windows (briefly
// exposing the desktop) and resets the main browser window to its configured size — observed as the
// window "jumping to full screen" shortly after pressing Reload.
@property (nonatomic, copy) NSArray<NSString *> *lastScreenConfigurationSignature;
- (BOOL) relaxKioskModeForPermissionDialog;
- (void) restoreKioskModeAfterPermissionDialog;
- (void) presentLocationServicesWaitAlertWithCompletion:(void (^)(void))completion;
- (void) presentLocationServicesWaitAlertRaisingSystemSettings:(BOOL)raiseSystemSettings
                                                    completion:(void (^)(void))completion;
@end


@implementation SEBController


#pragma mark - Properties and Accessors

@synthesize f3Pressed;	//create getter and setter for F3 key pressed flag
@synthesize quittingMyself;	//create getter and setter for flag that SEB is quitting itself
@synthesize quittingSession;
@synthesize capWindows;
@synthesize lockdownWindows;

- (NSString *)accessibilityMessageString {
    return [NSString stringWithFormat:NSLocalizedString(@"%@ needs Accessibility permissions to read the title of the active (frontmost) window of any app for screen proctoring. %@ is using these Accessiblilty permissions ONLY during screen proctoring sessions. Grant access to %@ in System Settings / Security & Privacy / Accessibility.", @""), SEBShortAppName, SEBShortAppName, SEBFullAppNameClassic];
}

- (NSString *)privacyFilesFoldersMessageString {
    return [NSString stringWithFormat:NSLocalizedString(@"Grant access in System Settings / Privacy & Security / Files & Folders / %@.", @""), SEBFullAppNameClassic];
}

- (SEBOSXSessionState *) sessionState
{
    if (!_sessionState) {
        _sessionState = [[SEBOSXSessionState alloc] init];
    }
    return _sessionState;
}


- (AssessmentConfigurationManager *) assessmentConfigurationManager
{
    if (!_assessmentConfigurationManager) {
        _assessmentConfigurationManager = [AssessmentConfigurationManager new];
    }
    return _assessmentConfigurationManager;
}


- (SEBFileManager *) sebFileManager
{
    if (!_sebFileManager) {
        _sebFileManager = [[SEBFileManager alloc] init];
    }
    return _sebFileManager;
}


- (SEBOSXConfigFileController *) configFileController
{
    if (!_configFileController) {
        _configFileController = [[SEBOSXConfigFileController alloc] init];
        _configFileController.sebController = self;
    }
    return _configFileController;
}


- (SEBOSXBrowserController *) browserController
{
    if (!_browserController) {
        _browserController = [[SEBOSXBrowserController alloc] init];
        _browserController.sebController = self;
    }
    return _browserController;
}


- (ProcessListViewController *) processListViewController
{
    if (!_processListViewController) {
        _processListViewController = [[ProcessListViewController alloc] initWithNibName:@"ProcessListView" bundle:nil];
        _processListViewController.delegate = self;
    }
    return _processListViewController;
}


- (SEBBatteryController *) batteryController
{
    if (!_batteryController) {
        _batteryController = [[SEBBatteryController alloc] init];
    }
    return _batteryController;
}


- (SEBWiFiController *) wifiController
{
    if (!_wifiController) {
        _wifiController = [[SEBWiFiController alloc] init];
    }
    return _wifiController;
}


- (AboutWindowController *) aboutWindowController
{
    if (!_aboutWindowController) {
        _aboutWindowController = [[AboutWindowController alloc] initWithWindow:_aboutWindow];
    }
    return _aboutWindowController;
}


- (HUDController *) hudController
{
    if (!_hudController) {
        _hudController = [[HUDController alloc] init];
    }
    return _hudController;
}


- (SEBOSXLockedViewController*)sebLockedViewController
{
    _sebLockedViewController.sebController = self;
    return _sebLockedViewController;
}


- (ServerController *)serverController
{
    if (!_serverController) {
        _serverController = [[ServerController alloc] init];
        _serverController.delegate = self;
    }
    return _serverController;
}


- (SEBScreenProctoringController *)screenProctoringController
{
    if (!_screenProctoringController) {
        _screenProctoringController = [[SEBScreenProctoringController alloc] init];
        _screenProctoringController.delegate = self;
        _screenProctoringController.spsControllerUIDelegate = self;
    }
    return _screenProctoringController;
}


- (TransmittingCachedScreenShotsViewController *) transmittingCachedScreenShotsViewController
{
    if (!_transmittingCachedScreenShotsViewController) {
        _transmittingCachedScreenShotsViewController = [[TransmittingCachedScreenShotsViewController alloc] initWithNibName:@"TransmittingCachedScreenShotsView" bundle:nil];
        _transmittingCachedScreenShotsViewController.uiDelegate = self;
    }
    return _transmittingCachedScreenShotsViewController;
}


- (SEBZoomController *)zoomController
{
    if (!_zoomController) {
        _zoomController = [[SEBZoomController alloc] init];
//        _zoomController.proctoringUIDelegate = self;
    }
    return _zoomController;
}


#pragma mark - Class and Instance Initialization

+ (void) initialize
{
    [[MyGlobals sharedMyGlobals] setFinishedInitializing:NO];
    [[MyGlobals sharedMyGlobals] setStartKioskChangedPresentationOptions:NO];
    [[MyGlobals sharedMyGlobals] setLogLevel:DDLogLevelDebug];
    
    SEBWindowSizeValueTransformer *windowSizeTransformer = [[SEBWindowSizeValueTransformer alloc] init];
    [NSValueTransformer setValueTransformer:windowSizeTransformer
                                    forName:@"SEBWindowSizeTransformer"];
    
    BoolValueTransformer *boolValueTransformer = [[BoolValueTransformer alloc] init];
    [NSValueTransformer setValueTransformer:boolValueTransformer
                                    forName:@"BoolValueTransformer"];
    
    IsEmptyCollectionValueTransformer *isEmptyCollectionValueTransformer = [[IsEmptyCollectionValueTransformer alloc] init];
    [NSValueTransformer setValueTransformer:isEmptyCollectionValueTransformer
                                    forName:@"isEmptyCollectionValueTransformer"];
    
    NSTextFieldNilToEmptyStringTransformer *textFieldNilToEmptyStringTransformer = [[NSTextFieldNilToEmptyStringTransformer alloc] init];
    [NSValueTransformer setValueTransformer:textFieldNilToEmptyStringTransformer
                                    forName:@"NSTextFieldNilToEmptyStringTransformer"];

    // Used by the "Certificates: Advanced" table's textColor binding (colors
    // expired certificates red). Must be registered, otherwise resolving the
    // binding raises an exception when the table draws — fatal on macOS 15+,
    // which crashes when the Advanced sheet is opened (SEBMAC cert-advanced crash).
    NSColorValueTransformer *colorValueTransformer = [[NSColorValueTransformer alloc] init];
    [NSValueTransformer setValueTransformer:colorValueTransformer
                                    forName:@"NSColorValueTransformer"];
}


- (id)init {
    self = [super init];
    if (self) {
        // Get SEB's PID
        NSRunningApplication *sebRunningApp = [NSRunningApplication currentApplication];
        sebPID = [sebRunningApp processIdentifier];

        _modalAlertWindows = [NSMutableArray new];
        _startingUp = true;
        self.systemManager = [[SEBSystemManager alloc] init];
        
        // Initialize console loggers
#ifdef DEBUG
        // We show log messages only in Console.app and the Xcode console in debug mode
        [DDLog addLogger:[DDOSLogger sharedInstance]];
#endif
        
        // Initialize a temporary logger unconditionally with the Debug log level
        // and the standard log file path, so SEB can log startup events before
        // settings are initialized
        [self initializeTemporaryLogger];
        
        [[MyGlobals sharedMyGlobals] setPreferencesReset:NO];
        [[MyGlobals sharedMyGlobals] setCurrentConfigURL:nil];
        [MyGlobals sharedMyGlobals].reconfiguredWhileStarting = NO;
        
        if (!_inactiveScreenWindows) {
            _inactiveScreenWindows = [NSMutableArray new];
        }
        
        // Add an observer for the request to unconditionally exit SEB
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(requestedExit:)
                                                     name:@"requestExitNotification" object:nil];
        
        
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        
        // Set default preferences for the case there are no user prefs yet
        // and set flag for displaying alert to new users
        firstStart = [preferences setSEBDefaults];
        // If reverting local client settings to default, allow to open Settings
        [[NSUserDefaults standardUserDefaults] setSecureBool:YES forKey:@"org_safeexambrowser_SEB_allowPreferencesWindow"];

        // Check if there is a SebClientSettings.seb file saved in the preferences directory
        [self.configFileController reconfigureClientWithSebClientSettings];
        
        // Initialize file logger if it's enabled in client (!) settings,
        // from this point on settings for log level and directory are considered
        [self initializeLogger];
        
        // Get default WebKit browser User Agent and create
        // default SEB User Agent
        _temporaryWebView = [WKWebView new];
        [_temporaryWebView evaluateJavaScript:@"navigator.userAgent" completionHandler:^(NSString *defaultUserAgent, NSError * _Nullable error) {
            [SEBBrowserController createSEBUserAgentFromDefaultAgent:defaultUserAgent];
            self.temporaryWebView = nil;
            DDLogInfo(@"Default browser user agent string: %@", [[MyGlobals sharedMyGlobals] valueForKey:@"defaultUserAgent"]);
        }];

        // Cache current settings for Siri and dictation
        [_systemManager cacheCurrentSystemSettings];

        // Regardless if switching to third party applications is allowed in current settings,
        // we need to first open the background cover windows with standard window levels
        [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];

        _reloadPageUIElement = [ReloadPageUIElement new];
    }
    return self;
}


#pragma mark - Initialization When UI Is Available

- (void)awakeFromNib
{
    DDLogDebug(@"%s", __FUNCTION__);
    
//    NSApplicationPresentationOptions presentationOptions = (NSApplicationPresentationDisableForceQuit + NSApplicationPresentationHideDock);
//    DDLogDebug(@"NSApp setPresentationOptions: %lo", presentationOptions);
//    [NSApp setPresentationOptions:presentationOptions];

    // Flag initializing
    quittingMyself = false; //flag to know if quit application was called externally
    
    // Terminate invisibly running applications
    if ([NSRunningApplication respondsToSelector:@selector(terminateAutomaticallyTerminableApplications)]) {
        [NSRunningApplication terminateAutomaticallyTerminableApplications];
    }
    
    // Save the bundle ID of all currently running apps which are visible in a array
    NSArray *runningApps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSRunningApplication *iterApp;
    visibleApps = [NSMutableArray array]; //array for storing bundleIDs of visible apps
    
    DDLogVerbose(@"Running applications at application start");
    for (iterApp in runningApps) {
        BOOL isHidden = [iterApp isHidden];
        NSString *appBundleID = [iterApp valueForKey:@"bundleIdentifier"];
        DDLogVerbose(@"%@, bundle ID: %@", iterApp.localizedName, appBundleID);
        if ((appBundleID != nil) & !isHidden) {
            [visibleApps addObject:appBundleID]; //add ID of the visible app
        }
        if ([iterApp ownsMenuBar]) {
            DDLogDebug(@"App %@ owns menu bar", iterApp);
        }
    }
    
    [[ProcessManager sharedProcessManager] updateMonitoredProcesses];
    
    /// Setup Notifications
    
    // Add an observer for the notification that another application became active (SEB got inactive)
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(regainActiveStatus:)
                                                 name:NSApplicationDidResignActiveNotification
                                               object:NSApp];
    
    //#ifndef DEBUG
    // Add an observer for the notification that another application was unhidden by the finder
    NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
    [[workspace notificationCenter] addObserver:self
                                       selector:@selector(regainActiveStatus:)
                                           name:NSWorkspaceDidActivateApplicationNotification
                                         object:nil];
    
    // Add an observer for the notification that another application was unhidden by the finder
    [[workspace notificationCenter] addObserver:self
                                       selector:@selector(regainActiveStatus:)
                                           name:NSWorkspaceDidUnhideApplicationNotification
                                         object:nil];
    
    // Add an observer for the notification that another application was unhidden by the finder
    //    [[workspace notificationCenter] addObserver:self
    //                                       selector:@selector(regainActiveStatus:)
    //                                           name:NSWorkspaceWillLaunchApplicationNotification
    //                                         object:nil];
    //
    // Add an observer for the notification that another application was launched
    [[workspace notificationCenter] addObserver:self
                                       selector:@selector(appLaunch:)
                                           name:NSWorkspaceDidLaunchApplicationNotification
                                         object:nil];
    
    // Add key/value observing for any new application/process being run
    // also background apps or for apps that have the LSUIElement key in their Info.plist file
    static const void *kMyKVOContext = (void*)&kMyKVOContext;

    [[NSWorkspace sharedWorkspace] addObserver:self
                                    forKeyPath:@"runningApplications"
                                       options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld
                                       context:NULL];
    
    [[NSWorkspace sharedWorkspace] addObserver:self
                                    forKeyPath:@"isTerminated"
                                       options:NSKeyValueObservingOptionNew // maybe | NSKeyValueObservingOptionInitial
                                       context:NULL];
    
    // Add an observer for the notification that another application was unhidden by the finder
    [[workspace notificationCenter] addObserver:self
                                       selector:@selector(spaceSwitch:)
                                           name:NSWorkspaceActiveSpaceDidChangeNotification
                                         object:nil];
    
    //#endif
    // Add an observer for the notification that SEB became active
    // With third party apps and Flash fullscreen it can happen that SEB looses its
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(SEBgotActive:)
                                                 name:NSApplicationDidBecomeActiveNotification
                                               object:NSApp];
    
    // Add an observer for changes of the Presentation Options
    [NSApp addObserver:self
            forKeyPath:@"currentSystemPresentationOptions"
               options:NSKeyValueObservingOptionNew
               context:NULL];
    
    sebInstance = [NSRunningApplication currentApplication];
    
    [sebInstance addObserver:self
                  forKeyPath:@"isActive"
                     options:NSKeyValueObservingOptionNew
                     context:NULL];
    
    // Add a observer for changes of the screen configuration. The notification is routed through a
    // debouncer (-screenParametersChanged:) rather than calling -adjustScreenLocking: directly:
    // macOS can deliver this notification in bursts (observed: every ~10 ms for over a minute while
    // SEB sat at a permission dialog), and -adjustScreenLocking: does heavy work (rebuilds covering
    // windows, repositions browser windows and the dock), so running it per notification is wasteful
    // and churns windows. Coalescing collapses a burst into a single adjustment after things settle.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(screenParametersChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:NSApp];
    
    // Add a observer for notification that the main browser window changed screen
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(changeMainScreen:)
                                                 name:@"mainScreenChanged" object:nil];
    
    // Add an observer for the request to conditionally exit SEB
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(requestedQuit:)
                                                 name:@"requestQuitNotification" object:nil];
    
    // Add an observer for the request to conditionally quit SEB with asking quit password
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(quitLinkDetected:)
                                                 name:@"quitLinkDetected" object:nil];
    
    // Add an observer for the request to quit SEB or session unconditionally
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(quitSEBOrSession)
                                                 name:@"requestQuitSEBOrSession" object:nil];
    
    // Add an observer for the request to start the kiosk mode
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(startKioskMode)
                                                 name:@"requestStartKioskMode" object:nil];
    
    // Add an observer for the request to reinforce the kiosk mode
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(requestedReinforceKioskMode:)
                                                 name:@"requestReinforceKioskMode" object:nil];
    
    // Add an observer for the request to show about panel
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(requestedShowAbout:)
                                                 name:@"requestShowAboutNotification" object:nil];
    
    // Add an observer for the request to close about panel
    [[NSNotificationCenter defaultCenter] addObserver:self.aboutWindowController
                                             selector:@selector(closeAboutWindow:)
                                                 name:@"requestCloseAboutWindowNotification" object:nil];
    
    // Add an observer for the request to show help
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(requestedShowHelp:)
                                                 name:@"requestShowHelpNotification" object:nil];
    
    // Add an observer for the notification that preferences were closed
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(preferencesClosed:)
                                                 name:@"preferencesClosed" object:nil];
    
    // Add an observer for the notification that preferences were closed and SEB should be restarted
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(preferencesClosedRestartSEB:)
                                                 name:@"preferencesClosedRestartSEB" object:nil];
    // Add an observer for the notification that a previously interrupted exam was re-opened
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedReOpeningExam" object:nil];
    // Add an observer for the notification that a screen sharing session become active
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedScreenSharing" object:nil];
    // Add an observer for the notification that Siri was invoked
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedSiri" object:nil];
    // Add an observer for the notification that dictation was invoked
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedDictation" object:nil];
    // Add an observer for the notification that a prohibited process was started
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedProhibitedProcess" object:nil];
    // Add an observer for the notification that a previously interrupted exam was re-opened
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedSIGSTOP" object:nil];
    // Add an observer for the notification that a there is no required built-in display available
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"detectedRequiredBuiltinDisplayMissing" object:nil];
    // Add an observer for the notification that proctoring failed
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"proctoringFailed" object:nil];
    // Add an observer for the notification when SEB is locked by SEB Server
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lockSEB:)
                                                 name:@"lockSEB" object:nil];
    // Add an observer for the notification necessary for the correct key view loop
    // for tabbing/VoiceOver through the browser window (toolbar) and Dock
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(goToDockButtonBecameFirstResponder)
                                                 name:@"goToDockButtonBecameFirstResponder" object:nil];

    
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event)
     {
        BOOL isLeftOption = (event.modifierFlags & NX_DEVICELALTKEYMASK) != 0;
        BOOL isLeftShift = (event.modifierFlags & NX_DEVICELSHIFTKEYMASK) != 0;
        BOOL isShift = (event.modifierFlags & NX_SHIFTMASK) != 0;
        BOOL isControl = (event.modifierFlags & NX_CONTROLMASK) != 0;
        self.tabPressedWhileDockIsKeyWindow = NO;
        self.tabPressedWhileWebViewIsFirstResponder = NO;
        self.shiftTabPressedWhileDockIsKeyWindow = NO;
        self.shiftTabPressedWhileWebViewIsFirstResponder = NO;
        if (isShift && event.keyCode == 48) { //Shift + Tab
            NSResponder *firstResponder = NSApp.keyWindow.firstResponder;
            if (NSApp.keyWindow == self.dockController.window) {
                self.shiftTabPressedWhileDockIsKeyWindow = YES;
            } else if (firstResponder.class == SEBOSXWKWebView.class || [firstResponder.className isEqualToString:@"WebHTMLView"]) {
                self.shiftTabPressedWhileWebViewIsFirstResponder = YES;
            } else if (firstResponder.class == SEBGoToDockButton.class && ([((NSButton *)firstResponder).identifier isEqualToString:@"toolbarGoToDockButton"] ||
                                                                           [((NSButton *)firstResponder).identifier isEqualToString:@"accessoryViewGoToDockButton"])) {
                [self.dockController activateDockFirstControl:NO];
                return nil;
            }
        } else if (event.keyCode == 48) { //Tab
            NSResponder *firstResponder = NSApp.keyWindow.firstResponder;
            id focusedUIElement = firstResponder.accessibilityFocusedUIElement;
            DDLogDebug(@"Tab key pressed, current key window: %@, current first responder: %@, current accessibilityFocusedUIElement: %@", NSApp.keyWindow, firstResponder, focusedUIElement);
            if (firstResponder.class == SEBBrowserWindow.class) {
                // This selects the first element on a web page directly after opening a new window
                // and pressing tab (without having to click the browser window first)
                [(SEBBrowserWindow *)firstResponder makeFirstResponder:[(SEBBrowserWindow *)firstResponder nativeWebView]];
            } else if (firstResponder.class == SEBOSXWKWebView.class || [firstResponder.className isEqualToString:@"WebHTMLView"]) {
                self.tabPressedWhileWebViewIsFirstResponder = YES;
            } else if (NSApp.keyWindow == self.dockController.window) {
                self.tabPressedWhileDockIsKeyWindow = YES;
            } else if (firstResponder.class == SEBGoToDockButton.class && [((NSButton *)firstResponder).identifier isEqualToString:@"accessoryViewGoToDockButton"]) {
                [self.browserController focusFirstElementInCurrentWindow];
                return nil;
            }
            
        }
        if (isLeftOption && !isLeftShift && event.keyCode == 48) {
            DDLogDebug(@"Left Option + Tab Key pressed!");
            [self.browserController activateNextOpenWindow];
            return nil;
        } else if (isLeftOption && isLeftShift && event.keyCode == 48) {
            DDLogDebug(@"Left Option + Left Shift + Tab Key pressed!");
            [self.browserController activatePreviousOpenWindow];
            return nil;
        } else if ((isControl || isShift) && event.keyCode == 0x63 ) {  //Ctrl/Shift + F3
            if (NSApp.keyWindow == self.dockController.window) {
                [self.browserController activateCurrentWindow];
            } else {
                [self.dockController activateDockFirstControl:YES];
            }
            return nil;
        } else if (event.keyCode == 0x63 ) {  //F3
            self->f3Pressed = YES;
            return nil;
        } else if (event.keyCode == 0x61 ) {  //F6
            if (self->f3Pressed) {    //if F3 got pressed before
                self->f3Pressed = NO;
                [self openPreferences:self]; //show preferences window
            }
            return nil;
        } else if (NSApp.keyWindow == self.dockController.window) {
            if (event.keyCode == kVK_UpArrow) {   //Cursor Up
                DDLogDebug(@"Cursor Up Key inside Dock pressed!");
                [self.dockController.window.firstResponder rightMouseDown:[NSEvent new]];
                return event;
            } else {
                return event;
            }
        }
        return event;
    }];
    
    
    // Prevent display sleep
#ifndef DEBUG
    IOPMAssertionCreateWithName(
                                kIOPMAssertionTypeNoDisplaySleep,
                                kIOPMAssertionLevelOn,
                                CFSTR("Safe Exam Browser Kiosk Mode"),
                                &assertionID1);
#else
    IOReturn success = IOPMAssertionCreateWithName(
                                                   kIOPMAssertionTypeNoDisplaySleep,
                                                   kIOPMAssertionLevelOn,
                                                   CFSTR("Safe Exam Browser Kiosk Mode"),
                                                   &assertionID1);
    if (success == kIOReturnSuccess) {
        DDLogDebug(@"Display sleep is switched off now.");
    }
#endif
    
    /*    // Prevent idle sleep
     success = IOPMAssertionCreateWithName(
     kIOPMAssertionTypeNoIdleSleep,
     kIOPMAssertionLevelOn,
     CFSTR("Safe Exam Browser Kiosk Mode"),
     &assertionID2);
     #ifdef DEBUG
     if (success == kIOReturnSuccess) {
     DDLogDebug(@"Idle sleep is switched off now.");
     }
     #endif
     */
    // Installing I/O Kit sleep/wake notification to cancel sleep
    
    IONotificationPortRef notifyPortRef; // notification port allocated by IORegisterForSystemPower
    io_object_t notifierObject; // notifier object, used to deregister later
    void* refCon = NULL; // this parameter is passed to the callback
    
    // register to receive system sleep notifications
    
    root_port = IORegisterForSystemPower( refCon, &notifyPortRef, MySleepCallBack, &notifierObject );
    if ( root_port == 0 )
    {
        DDLogError(@"IORegisterForSystemPower failed");
    } else {
        // add the notification port to the application runloop
        CFRunLoopAddSource( CFRunLoopGetCurrent(),
                           IONotificationPortGetRunLoopSource(notifyPortRef), kCFRunLoopCommonModes );
    }
    
    // Handling of Hotkeys for Preferences-Window
    f3Pressed = FALSE; //Initialize flag for first hotkey
}


- (void)removeKeyPathObservers
{
    [NSApp removeObserver:self
            forKeyPath:@"currentSystemPresentationOptions"];
    [[NSWorkspace sharedWorkspace] removeObserver:self
            forKeyPath:@"runningApplications"];
    [[NSWorkspace sharedWorkspace] removeObserver:self
            forKeyPath:@"isTerminated"];
//    [NSApp removeObserver:self
//            forKeyPath:@"isActive"];
}


- (void) firstDOMElementDeselected
{
    if (self.shiftTabPressedWhileWebViewIsFirstResponder) {
        [self.dockController activateDockFirstControl:NO];
    }
}

- (void) lastDOMElementDeselected
{
    if (self.tabPressedWhileWebViewIsFirstResponder) {
        [self.dockController activateDockFirstControl:YES];
    }
}

- (void) lastDockItemResignedFirstResponder
{
    if (self.tabPressedWhileDockIsKeyWindow) {
        [self.browserController activateInitialFirstResponderInCurrentWindow];
    }
}

- (void) firstDockItemResignedFirstResponder
{
    if (self.shiftTabPressedWhileDockIsKeyWindow) {
        [self.browserController focusLastElementInCurrentWindow];
    }
}

- (void) goToDockButtonBecameFirstResponder
{
    if (self.tabPressedWhileWebViewIsFirstResponder) {
        [self.dockController activateDockFirstControl:YES];
    }
}


- (id) currentDockAccessibilityParent
{
    return self.browserController.activeBrowserWindow.contentView;
}


#pragma mark - Application Delegate Methods
// (in order they are called)

- (void)applicationWillFinishLaunching:(NSNotification *)notification
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    // Create keyboard CGEvent for Return Key which is needed to close
    // a font download dialog which might be opened on some webpages
    keyboardEventReturnKey = CGEventCreateKeyboardEvent (NULL, (CGKeyCode)36, true);
    
    [[[NSWorkspace sharedWorkspace] notificationCenter]
     addObserver:self
     selector:@selector(lockSEB:)
     name:NSWorkspaceSessionDidBecomeActiveNotification
     object:nil];
    
    [[[NSWorkspace sharedWorkspace] notificationCenter]
     addObserver:self
     selector:@selector(lockSEB:)
     name:NSWorkspaceSessionDidResignActiveNotification
     object:nil];
}


// Prevent an untitled document to be opened at application launch
- (BOOL) applicationShouldOpenUntitledFile:(NSApplication *)sender {
    DDLogDebug(@"Invoked applicationShouldOpenUntitledFile with answer NO!");
    return NO;
}


// Tells the application delegate to open a single file.
// Returning YES if the file is successfully opened, and NO otherwise.
//
- (BOOL)application:(NSApplication *)theApplication openFile:(NSString *)filename
{
    if (filename) {
        NSURL *fileURL = [NSURL fileURLWithPathString:filename];
        DDLogDebug(@"%s file URL: %@", __FUNCTION__, fileURL);

        if (!_openingSettings) {
            _openingSettings = YES;
            if (_startingUp && !_alternateKeyPressed && !self.settingsOpen) {
                _openedURL = YES;
                DDLogDebug(@"%s Delay opening file %@ while starting up.", __FUNCTION__, filename);
                _openingSettingsFileURL = fileURL;
            } else {
                [self openFile:fileURL];
            }
        }
        return YES;
    } else {
        return NO;
    }
}


- (void)application:(NSApplication *)sender openURLs:(nonnull NSArray<NSURL *> *)urls
{
    DDLogDebug(@"%s", __FUNCTION__);

    // Check if any alerts are open in SEB, abort opening if yes
    if (_modalAlertWindows.count) {
        DDLogError(@"%lu Modal window(s) displayed, aborting before opening new settings.", (unsigned long)_modalAlertWindows.count);
        return;
    }
    
    NSURL *url = urls.firstObject;
    if (url.isFileURL) {
        [self application:sender openFile:url.absoluteString];
    } else {
        if (url && !_openingSettings) {
            // If we have any URL, we try to download and open (conditionally) a .seb file
            // hopefully linked by this URL (also supporting redirections and authentification)
            _openingSettings = YES;
            _openedURL = YES;
            DDLogInfo(@"openURLs event: Loading .seb settings file with URL %@", url.absoluteString);
            [self.browserController openConfigFromSEBURL:url];
        }
    }
}


- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    DDLogDebug(@"%s", __FUNCTION__);
    NSApp.presentationOptions |= (NSApplicationPresentationDisableForceQuit | NSApplicationPresentationHideDock);
    
    NSArray <NSString *> *libraryDirs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory,
                                                              NSLocalDomainMask | NSUserDomainMask,
                                                              YES);
    NSFileManager *fileManager= [NSFileManager defaultManager];

    for (NSString *libraryDir in libraryDirs) {
        BOOL isDir;
        NSString *keyBindingsFilePath = [libraryDir stringByAppendingPathComponent:KeyBindingsPath];
        if ([fileManager fileExistsAtPath:keyBindingsFilePath isDirectory:&isDir]) {
            DDLogError(@"Cocoa Text System key bindings file detected: at path %@", keyBindingsFilePath);
            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:NSLocalizedString(@"Custom Key Binding Detected", @"")];
            [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"%@ doesn't allow to use custom key bindings. Please delete or rename the file at the path %@ and restart %@", @""), SEBShortAppName, keyBindingsFilePath, SEBShortAppName]];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
            [modalAlert setAlertStyle:NSAlertStyleCritical];
            void (^keyBindingDetectedHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
                [self requestedExit:nil];
            };
            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))keyBindingDetectedHandler];
            return;
        }
    }
    
    // Check if the font download alert was triggered from a web page
    // and SEB didn't had Accessibility permissions
    // and therefore was terminated to prevent a modal lock
    if (@available(macOS 10.9, *)) {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        if ([preferences persistedSecureBoolForKey:fontDownloadAttemptedKey]) {
            
            NSDictionary *options = @{(__bridge id)
                                      kAXTrustedCheckOptionPrompt : @YES};
            // Check if we're trusted - and the option means "Prompt the user
            // to trust this app in System Preferences."
            NSAlert *modalAlert = nil;
            void (^accessibilityPermissionsAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
                [preferences setPersistedSecureBool:NO forKey:fontDownloadAttemptedKey];
                [preferences setPersistedSecureObject:@"" forKey:fontDownloadAttemptedOnPageTitleKey];
                [preferences setPersistedSecureObject:@"" forKey:fontDownloadAttemptedOnPageURLOrPlaceholderKey];
                [self applicationDidFinishLaunchingProceed];
            };
            if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                modalAlert = [self newAlert];
                [modalAlert setMessageText:NSLocalizedString(@"Accessibility Permissions Required", @"")];
                [modalAlert setInformativeText:[NSString stringWithFormat:@"%@\n\n%@", [NSString stringWithFormat:NSLocalizedString(@"%@ needs Accessibility permissions to close the font download dialog displayed when a webpage tries to use a font not installed on your Mac. Grant access to %@ in Security & Privacy located in System Settings.", @""), SEBShortAppName, SEBFullAppNameClassic], [NSString stringWithFormat:NSLocalizedString(@"If you don't grant access to %@, you cannot use such webpages. Last time %@ was running, the webpage with the title '%@' (%@) tried to download a font.", @""), SEBShortAppName, SEBShortAppName, [preferences persistedSecureObjectForKey:fontDownloadAttemptedOnPageTitleKey], [preferences persistedSecureObjectForKey:fontDownloadAttemptedOnPageURLOrPlaceholderKey]]]];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                [modalAlert setAlertStyle:NSAlertStyleCritical];
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow
                  completionHandler:(void (^)(NSModalResponse answer))accessibilityPermissionsAlertOK];
            } else {
                accessibilityPermissionsAlertOK(NSModalResponseOK);
            }
        }
    }
    
    // Location Services authorization is NOT requested here anymore: at launch SEB may
    // only be opening the Preferences window (e.g. option key held), where prompting would
    // be wrong. It is now requested when the exam session actually starts (see
    // -didFinishLaunchingWithSettingsProcessesChecked), before AAC assessment mode begins.

    // Show the About SEB Window
    _alternateKeyPressed = [self alternateKeyCheck];
    if (_alternateKeyPressed == NO) {
        [self.aboutWindowController showAboutWindowForSeconds:2];
    }

    if (!_waitingForLocationAuth) {
        [self applicationDidFinishLaunchingProceed];
    }
    // Note: Location Services is no longer requested at launch; it is requested at
    // exam-session start (see -didFinishLaunchingWithSettingsProcessesChecked), so
    // _waitingForLocationAuth is not set here.
}

- (void)applicationDidFinishLaunchingProceed
{
    if (!_isReconfiguringToMDMConfig) {
        if (_openingSettings && _openingSettingsFileURL) {
            DDLogDebug(@"%s Open file: %@", __FUNCTION__, _openingSettingsFileURL);
            [self openFile:_openingSettingsFileURL];
            _openingSettingsFileURL = nil;
        } else {
            [self didFinishLaunchingWithSettings];
        }
    }
}


#pragma mark - Open configuration file

- (void)openFile:(NSURL *)sebFileURL
{
    DDLogDebug(@"%s Open file: %@", __FUNCTION__, sebFileURL.absoluteString);
    
    DDLogInfo(@"Open file event: Loading .seb settings file with URL %@", sebFileURL);
    
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    
    _alternateKeyPressed = [self alternateKeyCheck];
    
    // Check if preferences window is open
    if (self.settingsOpen) {
        
        /// Open settings file in preferences window for editing
        
        [self.preferencesController openSEBPrefsAtURL:sebFileURL];
        
    } else {
        
        /// Open settings file for exam/reconfiguring client
        
        // Check if any alerts are open in SEB, abort opening if yes
        if (_modalAlertWindows.count > 0) {
            DDLogError(@"%lu Modal window(s) displayed, aborting before opening new settings.", (unsigned long)_modalAlertWindows.count);
        }
        
        // Check if SEB is in an exam session and reconfiguring isn't allowed
        if (!_startingUp && ![self.browserController isReconfiguringAllowedFromURL:sebFileURL]) {
            _openingSettings = NO;
            return;
        }
        
        if (_alternateKeyPressed) {
            DDLogInfo(@"Option/alt key being held while SEB is started, will open Preferences window.");
            if (self.aboutWindow.isVisible) {
                DDLogDebug(@"%s About SEB window is visible, attempting to close it.", __FUNCTION__);
                [self closeAboutWindow];
            }
            [self.preferencesController openSEBPrefsAtURL:sebFileURL];
        }
        
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_downloadAndOpenSebConfig"]) {
            NSError *error = nil;
            NSData *sebData = [NSData dataWithContentsOfURL:sebFileURL options:NSDataReadingUncached error:&error];
            
            if (!error) {
                // Save the path to the file for possible editing in the preferences window
                [[MyGlobals sharedMyGlobals] setCurrentConfigURL:sebFileURL];
                
                // Decrypt and store the .seb config file
                [self.configFileController storeNewSEBSettings:sebData
                                                    forEditing:NO
                                                      callback:self
                                                      selector:@selector(storeNewSEBSettingsSuccessful:)];
                return;
            } else {
                //ToDo: Show alert for file loading error
            }
        } else {
            [self.browserController showAlertNotAllowedDownloadingAndOpeningSebConfig:YES];
        }
    }
    _openingSettings = NO;
}


- (void)storeNewSEBSettings:(NSData *)sebData
                 forEditing:(BOOL)forEditing
     forceConfiguringClient:(BOOL)forceConfiguringClient
      showReconfiguredAlert:(BOOL)showReconfiguredAlert
                   callback:(id)callback
                   selector:(SEL)selector
{
    DDLogDebug(@"%s forEditing: %d forceConfiguringClient: %d showReconfiguredAlert: %d callback: %@ selector: %@", __FUNCTION__, forEditing, forceConfiguringClient, showReconfiguredAlert, callback, NSStringFromSelector(selector));
    [self.configFileController storeNewSEBSettings:sebData
                                     forEditing:forEditing
                         forceConfiguringClient:forceConfiguringClient
                          showReconfiguredAlert:showReconfiguredAlert
                                       callback:callback
                                       selector:selector];
}


- (void) storeNewSEBSettingsSuccessful:(NSError *)error
{
    DDLogDebug(@"%s, error: %@", __FUNCTION__, error);
    
    if (!error) {
        // If successfull start/restart with new settings
        _openingSettings = NO;
        
        [self updateAACAvailablility];
        
        if (!_startingUp) {
            // SEB is being reconfigured by opening a config file
            [self requestedRestart];
        } else {
            [self didFinishLaunchingWithSettings];
        }
        
    } else {
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:[error.userInfo objectForKey:NSLocalizedDescriptionKey]];
        [modalAlert setInformativeText:[error.userInfo objectForKey:NSLocalizedFailureReasonErrorKey]];
        [modalAlert addButtonWithTitle:(!_establishingSEBServerConnection && !_startingUp) ? NSLocalizedString(@"OK", @"") : (!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Quit Session", @""))];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^storeNewSEBSettingsNotSuccessfulHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            if (self.startingUp) {
                // we quit, as decrypting the config wasn't successful
                DDLogError(@"SEB was started with a SEB Config File as argument, but decrypting this configuration failed: Terminating.");
                [self requestedExit:nil]; // Quit SEB
            } else if (self.establishingSEBServerConnection) {
                [self sessionQuitRestart:NO];
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))storeNewSEBSettingsNotSuccessfulHandler];
        _openingSettings = NO;
    }
}


#pragma mark - Methods called after starting up by opening settings successfully

- (void)didOpenSettings
{
    DDLogDebug(@"%s", __FUNCTION__);
    _openingSettings = NO;
    [self updateAACAvailablility];

    if (_startingUp) {
        // If SEB was just started (by opening a config file)
        [self didFinishLaunchingWithSettings];
        
    } else {
        // SEB is being reconfigured by opening a config file
        [self requestedRestart];
    }
}


- (void)didFinishLaunchingWithSettings
{
    DDLogDebug(@"%s", __FUNCTION__);
    _runningProhibitedProcesses = [NSMutableArray new];
    _terminatedProcessesExecutableURLs = [NSMutableSet new];
    _loggedStartedAppTimestamps = [NSMutableDictionary new];

    _alternateKeyPressed = [self alternateKeyCheck];

    if (_alternateKeyPressed) {
        DDLogInfo(@"Option/alt key being held while SEB is started, will open Preferences window.");
        if (self.aboutWindow.isVisible) {
            DDLogDebug(@"%s About SEB window is visible, attempting to close it.", __FUNCTION__);
            [self closeAboutWindow];
        }
        [self saveCurrentPasteboardString];
        [self openPreferences:self];

    } else {
        [self updateAACAvailablility];
        DDLogInfo(@"isAACEnabled = %hhd", _isAACEnabled);

        // Reset SEB Browser
        [self.browserController resetBrowser];

        if (!_openingSettings) {
            void (^initSEB)(void) = ^{
                // Initialize SEB according to client settings
                [self conditionallyInitSEBWithCallback:self
                                              selector:@selector(didFinishLaunchingWithSettingsProcessesChecked)];
            };
            if (_isAACEnabled) {
                // AAC: Location Services (needed for Wi-Fi SSID) must be requested while AAC is
                // OFF. AAC is started deep inside -conditionallyInitSEBWithCallback: and can't be
                // interrupted to show a prompt, so the request is deferred to just before the
                // assessment session begins (and on every AAC (re)start) — see
                // -conditionallyStartAACWithCallback:.
                initSEB();
            } else {
                // Classic kiosk mode: request now, before lockdown starts. No-op if
                // hideWiFiControls is set or access is already granted.
                [self requestLocationServicesAuthorizationWithContinuation:initSEB];
            }
        } else if (_isAACEnabled == NO) {
            // Cover all attached screens with cap windows to prevent clicks on desktop making finder active
            [self coverScreens];
        }
    }
}

- (void)didFinishLaunchingWithSettingsProcessesChecked
{
    if (_isAACEnabled == NO) {
        // Check for command key being held down
        [self appSwitcherCheck];
        
        // Cover all attached screens with cap windows to prevent clicks on desktop making finder active
        [self coverScreens];

        // Block screen shots
//        if ([NSUserDefaults standardUserDefaults].blockScreenShotsLegacy) {
//            [self killScreenCaptureAgent];
//        }
        [self.systemManager preventScreenCapture];
    }
    // Start system monitoring and prevent to start SEB if specific
    // system features are activated
    
    [self startSystemMonitoring];
    
    // Set up SEB Browser
    
    self.browserController.reinforceKioskModeRequested = YES;
    
    // Open the main browser window
    DDLogDebug(@"%s openMainBrowserWindow", __FUNCTION__);
    
    [self startExamWithFallback:NO];

    // SEB finished starting up, reset the flag for starting up
    _startingUp = false;

    [self performSelector:@selector(performAfterStartActions:) withObject: nil afterDelay: 2];
    
    if (_openingSettings && _openingSettingsFileURL) {
        DDLogDebug(@"%s Open file: %@", __FUNCTION__, _openingSettingsFileURL);
        [self performSelector:@selector(openFile:) withObject: _openingSettingsFileURL.copy afterDelay: 2.5];
        _openingSettingsFileURL = nil;
    }

}


- (void) startExamWithFallback:(BOOL)fallback
{
    DDLogInfo(@"%s", __FUNCTION__);
    if (_establishingSEBServerConnection == YES && !fallback) {
        [AccessibilityFeaturesManager controlVoiceOver];
        _startingExamFromSEBServer = YES;
        [self.serverController startExamFromServer];
    } else {
        if (self.sebServerConnectionEstablished && [[NSUserDefaults standardUserDefaults] secureIntegerForKey:@"org_safeexambrowser_SEB_sebMode"] == sebModeSebServer) {
            // Stop/Reset proctoring
            [self stopProctoringWithCompletion:^{
                DDLogDebug(@"%s Conditionally closed (optional) proctoring", __FUNCTION__);
                    DDLogInfo(@"%s: There is already a SEB Server session running and the new session is also a SEB Server session: Terminate the running SEB Server session before starting the new one.", __FUNCTION__);
                    [self conditionallyCloseSEBServerConnectionWithRestart:NO completion:^(BOOL restart) {
                        self.establishingSEBServerConnection = NO;
                        DDLogDebug(@"%s Conditionally closed (optional) SEB Server connection (restart: %d)", __FUNCTION__, restart);
                        run_on_ui_thread(^{
                            [self startExamAccessibilityCheckWithFallback:fallback];
                        });
                    }];
            }];
            
        } else {
            [self startExamAccessibilityCheckWithFallback:fallback];
        }
    }
}


- (void) startExamAccessibilityCheckWithFallback:(BOOL)fallback
{
    DDLogInfo(@"%s", __FUNCTION__);
    [AccessibilityFeaturesManager controlVoiceOver];

    [self startExamFromSEBServerWithFallback:fallback];
}


- (void) startExamFromSEBServerWithFallback:(BOOL)fallback
{
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        if ([preferences secureIntegerForKey:@"org_safeexambrowser_SEB_sebMode"] == sebModeSebServer &&
            !fallback) {
            NSString *sebServerURLString = [preferences secureStringForKey:@"org_safeexambrowser_SEB_sebServerURL"];
            NSDictionary *sebServerConfiguration = [preferences secureDictionaryForKey:@"org_safeexambrowser_SEB_sebServerConfiguration"];
            _establishingSEBServerConnection = YES;
            NSError *error = [self.serverController connectToServer:[NSURL URLWithString:sebServerURLString] withConfiguration:sebServerConfiguration];
            if (!error) {
                // All necessary information for connecting to SEB Server was available in settings:
                // try to connect to SEB Server and wait for delegate method to be called with success/failure
                [self showSEBServerView];
                return;
            } else {
                // Cannot connect as some SEB Server settings/API endpoints are missing
                [self didFailWithError:error fatal:YES];
                return;
            }
        }
        // ToDo: Implement Initial Configuration Assistant
        //        NSString *startURLString = [[NSUserDefaults standardUserDefaults] secureStringForKey:@"org_safeexambrowser_SEB_startURL"];
        //        NSURL *startURL = [NSURL URLWithString:startURLString];
        //        if (startURLString.length == 0 ||
        //            (([startURL.host hasSuffix:@"safeexambrowser.org"] ||
        //              [startURL.host hasSuffix:SEBWebsiteShort]) &&
        //             [startURL.path hasSuffix:@"start"]))
        //        {
        //            // Start URL was set to the default value, show init assistant
        //            [self openInitAssistant];
        //        } else {
                    _sessionRunning = true;
                    
                    // Load all open web pages from the persistent store and re-create webview(s) for them
                    // or if no persisted web pages are available, load the start URL
                    [self.browserController openMainBrowserWindow];
                    
        // Persist start URL of a "secure" exam
        [self persistSecureExamStartURL:self.sessionState.startURL.absoluteString configKey:self.configKey];
        //        }

}

// Persist start URL of a secure exam
- (void) persistSecureExamStartURL:(NSString *)startURLString configKey:(NSData *)configKey
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if (preferences.secureSession) {
        currentExamStartURL = startURLString;
        currentExamConfigKey = configKey;
        [self.sebLockedViewController addLockedExam:currentExamStartURL configKey: currentExamConfigKey];
    } else {
        currentExamStartURL = nil;
        currentExamConfigKey = nil;
    }
    self.isReconfiguringToMDMConfig = NO;
}

#pragma mark - Connecting to SEB Server

- (void) showSEBServerView
{
    _sebServerViewController = [SEBServerOSXViewController new];
    _sebServerViewController.sebServerController = self.serverController.sebServerController;
    self.serverController.sebServerController.serverControllerUIDelegate = _sebServerViewController;
    _sebServerViewController.serverControllerDelegate = self;
    NSWindow *sebServerViewWindow;
    sebServerViewWindow = [NSWindow windowWithContentViewController:_sebServerViewController];
    if (_sessionState.allowSwitchToApplications) {
        [sebServerViewWindow setLevel:NSModalPanelWindowLevel-1];
    } else {
        [sebServerViewWindow setLevel:NSMainMenuWindowLevel+5];
    }
    sebServerViewWindow.title = NSLocalizedString(@"Connecting to SEB Server", @"");
    sebServerViewWindow.delegate = _sebServerViewController;
    NSWindowController *sebServerViewWindowController = [[NSWindowController alloc] initWithWindow:sebServerViewWindow];
    _sebServerViewWindowController = sebServerViewWindowController;
    [_sebServerViewWindowController showWindow:nil];

    _sebServerViewDisplayed = YES;
    [_sebServerViewController updateExamList];
}

- (void) closeServerView
{
    _sebServerViewWindowController.window.delegate = nil;
    [_sebServerViewWindowController close];
    _sebServerViewController = nil;
    _sebServerViewDisplayed = NO;
}


- (void) startBatteryMonitoringWithDelegate:(id)delegate
{
    [self.batteryController addDelegate:delegate];
    [self.batteryController startMonitoringBattery];
}


#pragma mark - Location Services (for WiFi SSID access)

// Requests Location Services authorization (needed for Wi-Fi SSID access) and runs
// `continuation` once the user has resolved it. If access is already granted (or we're
// on a system without this requirement), `continuation` runs immediately. Otherwise the
// system prompt is triggered and SEB's own waiting dialog is shown, blocking until the
// user grants, denies or skips — `continuation` runs from there.
//
// Called at exam-session start, BEFORE AAC assessment mode is enabled: under AAC the
// student can no longer reach System Settings to grant the permission.
- (void) requestLocationServicesAuthorizationWithContinuation:(void (^)(void))continuation
{
    // Location Services is only needed to read the current Wi-Fi SSID for the Wi-Fi
    // controls. If those are hidden in the active session's settings, never request it.
    // Checked here (not cached) so a reconfigured session that now shows the Wi-Fi
    // controls still triggers the request.
    if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_hideWiFiControls"]) {
        DDLogInfo(@"hideWiFiControls is set - not requesting Location Services authorization.");
        if (continuation) {
            continuation();
        }
        return;
    }
    if (@available(macOS 11.0, *)) {
        // Do NOT decide from a synchronous -authorizationStatus read: on macOS 11 a freshly
        // created CLLocationManager reports NotDetermined synchronously even when access is
        // actually already granted, which produced a spurious waiting dialog that briefly
        // flashed and then auto-dismissed once the real status arrived. The authoritative,
        // current status is only delivered via the -locationManagerDidChangeAuthorization:
        // delegate callback, which fires once shortly after the delegate is set. Defer the
        // grant / prompt / deny decision to -resolveInitialLocationAuthWithStatus:, driven
        // from that callback.
        self.locationAuthContinuation = continuation;
        _waitingForLocationAuth = YES;
        _resolvingInitialLocationAuth = YES;
        self.locationManager = [[CLLocationManager alloc] init];
        self.locationManager.delegate = self;

        // Fallback: if the initial delegate callback never arrives, resolve after a short
        // grace period from whatever status is then available, so startup can't hang.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf.resolvingInitialLocationAuth) {
                DDLogWarn(@"Location Services initial authorization callback did not arrive within grace period; resolving from current status.");
                [strongSelf resolveInitialLocationAuthWithStatus:strongSelf.locationManager.authorizationStatus];
            }
        });
        return;
    }
    // Pre-macOS 11: continue the session start immediately.
    if (continuation) {
        continuation();
    }
}

// Resolves the initial startup Location Services request from the first authoritative
// authorization status (from the delegate callback, or the grace-period fallback). Runs on
// the main queue. When already authorized, startup continues immediately with no dialog;
// otherwise SEB's waiting dialog is shown (triggering the system prompt when NotDetermined),
// which polls for a grant made via the prompt or System Settings and continues from there.
- (void) resolveInitialLocationAuthWithStatus:(CLAuthorizationStatus)status
{
    if (!_resolvingInitialLocationAuth) {
        return;
    }
    _resolvingInitialLocationAuth = NO;
    DDLogInfo(@"Resolving initial Location Services authorization from status: %d", (int)status);

    switch (status) {
        case kCLAuthorizationStatusNotDetermined: {
            // On macOS, starting a location service triggers the system authorization prompt.
            [self.locationManager startUpdatingLocation];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showStartupLocationServicesDeniedAlert];
            });
            break;
        }
        case kCLAuthorizationStatusDenied:
        case kCLAuthorizationStatusRestricted: {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showStartupLocationServicesDeniedAlert];
            });
            break;
        }
        default: {
            // Authorized (Always / WhenInUse): continue the session start immediately.
            [self.locationManager stopUpdatingLocation];
            [self finishWaitingForLocationAuthAndContinue];
            break;
        }
    }
}

// Resolves the Location Services wait (granted / denied / skipped) and resumes the
// pending session-start continuation exactly once.
- (void) finishWaitingForLocationAuthAndContinue
{
    _waitingForLocationAuth = NO;
    void (^continuation)(void) = self.locationAuthContinuation;
    self.locationAuthContinuation = nil;
    if (continuation) {
        continuation();
    }
}

// Opens the Location Services pane in System Settings AND brings System Settings to the
// foreground. A plain -openURL: launches it behind SEB's windows; the activating
// configuration makes it the active app.
- (void) openLocationServicesSystemSettings
{
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"];
    if (@available(macOS 11.0, *)) {
        NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
        configuration.activates = YES;
        [[NSWorkspace sharedWorkspace] openURL:url configuration:configuration completionHandler:nil];
    } else {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

// Raises an already-running System Settings above SEB's (re-shown, focus-stealing) waiting
// alert. Called from the startup poll timer, shortly after the alert is re-presented.
- (void) raiseSystemSettingsToForeground
{
    NSRunningApplication *settingsApp =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject;
    if (settingsApp) {
        [settingsApp activateWithOptions:NSApplicationActivateAllWindows];
    }
}

// Startup Location Services wait dialog: shown before the exam session start continues. Thin
// wrapper around the shared -presentLocationServicesWaitAlertWithCompletion: (which holds the
// wait/poll/auto-dismiss/System-Settings-raise machinery); the completion resumes the pending
// session-start continuation.
- (void) showStartupLocationServicesDeniedAlert
{
    if (!_waitingForLocationAuth) {
        // Already resolved (e.g. granted before this dispatched call ran)
        return;
    }
    [self presentLocationServicesWaitAlertWithCompletion:^{
        [self finishWaitingForLocationAuthAndContinue];
    }];
}

// Runtime Location Services wait dialog: shown when access is denied outside of initial startup
// (e.g. while reconfiguring a running session whose new settings show the Wi-Fi controls). Uses the
// same wait/poll/auto-dismiss behavior as at startup, so both cases behave identically. No
// continuation to resume, so the completion is nil.
- (void) showLocationServicesDeniedAlert
{
    [self presentLocationServicesWaitAlertWithCompletion:nil];
}

// Entry point for the first presentation of the Location Services wait dialog: do NOT force System
// Settings to the foreground yet. System Settings may already be open on a different (e.g. Full
// Disk Access) page from a preceding permission dialog; raising it here would confusingly surface
// that stale page. It is only brought forward — on the Location Services page — once the user
// presses "Open System Settings" (see the re-show below), which navigates there first.
- (void) presentLocationServicesWaitAlertWithCompletion:(void (^)(void))completion
{
    [self presentLocationServicesWaitAlertRaisingSystemSettings:NO completion:completion];
}

// Shared implementation of the Location Services wait dialog. Shows an alert pointing the user to
// System Settings and polls for authorization, auto-dismissing (and running `completion`) once
// access is granted; "Skip" also runs `completion`. During a reconfigure of a running classic-kiosk
// session the strict kiosk mode is temporarily downgraded (see -relaxKioskModeForPermissionDialog)
// so System Settings can be reached, and restored on every terminal path (granted / skipped) but
// not while re-showing after "Open System Settings". `raiseSystemSettings` controls whether the
// poll brings System Settings back to the front (only after the user opened the Location Services
// page via "Open System Settings"; NO on the first presentation).
- (void) presentLocationServicesWaitAlertRaisingSystemSettings:(BOOL)raiseSystemSettings
                                                    completion:(void (^)(void))completion
{
    if (@available(macOS 11.0, *)) {
        // If access was already granted (e.g. quickly via the system prompt), continue immediately
        CLLocationManager *freshManager = [[CLLocationManager alloc] init];
        CLAuthorizationStatus currentStatus = freshManager.authorizationStatus;
        if (currentStatus == kCLAuthorizationStatusAuthorized ||
            currentStatus == kCLAuthorizationStatusAuthorizedAlways) {
            [self restoreKioskModeAfterPermissionDialog];
            if (completion) {
                completion();
            }
            return;
        }
    }

    NSAlert *modalAlert = [self newAlert];
    [modalAlert setMessageText:NSLocalizedString(@"Location Services Required for Wi-Fi", @"")];
    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"%@ needs Location Services permission to display Wi-Fi network names and allow switching networks.%@Grant Location Services access to %@ in System Settings / Privacy & Security / Location Services. This dialog will close automatically once access is granted.", @""), SEBShortAppName, @"\n\n", SEBFullAppNameClassic]];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Open System Settings", @"")];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Skip", @"")];
    [modalAlert setAlertStyle:NSAlertStyleWarning];

    // Downgrade a running classic-kiosk session so System Settings can be shown in the foreground
    // while this dialog waits. Called after the alert exists (added to _modalAlertWindows in
    // -newAlert) so the alert is lowered too. No-op at startup (kiosk not yet started) and under AAC.
    [self relaxKioskModeForPermissionDialog];

    // Distinct response code used when polling auto-dismisses the alert
    static const NSModalResponse SEBLocationAuthGrantedResponse = 8250;

    // If System Settings was opened (by the "Open System Settings" button), the re-shown
    // modal alert re-activates SEB and covers it. Raise System Settings back to the front
    // once, from the (reliably-firing) poll timer below.
    __block BOOL raisedSystemSettings = NO;

    // Poll for authorization changes so we can auto-dismiss when granted.
    // [alert runModal] runs a nested modal run loop that does not reliably service
    // NSTimers on this OS, so we use a GCD dispatch source timer on a background queue
    // (fires independently of the main run loop) and hop to the main queue to stop the modal.
    dispatch_source_t pollSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                          dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
    dispatch_source_set_timer(pollSource,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                              (uint64_t)(1.0 * NSEC_PER_SEC),
                              (uint64_t)(100 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(pollSource, ^{
        // Raise System Settings above the re-shown SEB alert once, but only after the user opened
        // the Location Services page via "Open System Settings" (raiseSystemSettings == YES). On the
        // first presentation we must NOT raise it: System Settings may already be open on a stale
        // page (e.g. Full Disk Access from a preceding dialog), and surfacing that is confusing.
        // Called directly on this background queue, NOT hopped to the main queue: the main thread is
        // blocked in -[NSAlert runModal], which does not drain the main dispatch queue, so a
        // dispatch_async(main) would only run after the alert is dismissed.
        // -[NSRunningApplication activateWithOptions:] is thread-safe.
        if (raiseSystemSettings && !raisedSystemSettings) {
            raisedSystemSettings = YES;
            [self raiseSystemSettingsToForeground];
        }
        if (@available(macOS 11.0, *)) {
            // The authorizationStatus of an existing CLLocationManager is a cached value that
            // only updates when its delegate callback is delivered on the (currently blocked)
            // main run loop. Allocate a fresh instance to read the current live status.
            CLLocationManager *freshManager = [[CLLocationManager alloc] init];
            CLAuthorizationStatus currentStatus = freshManager.authorizationStatus;
            if (currentStatus == kCLAuthorizationStatusAuthorized ||
                currentStatus == kCLAuthorizationStatusAuthorizedAlways) {
                DDLogInfo(@"Location Services authorization granted while waiting - auto-dismissing alert");
                if (self.locationAuthPollSource) {
                    dispatch_source_cancel(self.locationAuthPollSource);
                    self.locationAuthPollSource = nil;
                }
                // Two presentation modes need two different dismissals:
                // - -runModal (macOS 12+, or macOS 11 without an active AAC session): the main
                //   thread is blocked in a modal run loop that does NOT drain the main dispatch
                //   queue, so a dispatch_async(main) dismissal would never run. -stopModalWithCode:
                //   breaks the modal loop directly from this background queue (as before).
                // - Sheet (macOS 11 under AAC): not a modal session, so -stopModalWithCode: is a
                //   no-op; end the sheet via its sheet parent on the main thread instead.
                // Both are harmless in the other mode (no modal session / no sheet parent).
                [NSApp stopModalWithCode:SEBLocationAuthGrantedResponse];
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSWindow *alertWindow = modalAlert.window;
                    if (alertWindow.sheetParent) {
                        [alertWindow.sheetParent endSheet:alertWindow returnCode:SEBLocationAuthGrantedResponse];
                    }
                });
            }
        }
    });
    self.locationAuthPollSource = pollSource;
    dispatch_resume(pollSource);

    void (^handler)(NSModalResponse) = ^void (NSModalResponse answer) {
        if (self.locationAuthPollSource) {
            dispatch_source_cancel(self.locationAuthPollSource);
            self.locationAuthPollSource = nil;
        }
        [self removeAlertWindow:modalAlert.window];
        DDLogInfo(@"Location Services wait alert dismissed (answer: %ld)", (long)answer);

        if (answer == NSAlertFirstButtonReturn) {
            // Open System Settings (visible because the kiosk mode has been downgraded for this
            // dialog, or isn't started yet at startup), then re-show the alert to keep waiting and
            // polling for authorization. Re-showing the modal re-activates SEB on top, so the
            // re-shown alert's poll timer raises System Settings back to the front (see
            // raiseSystemSettingsToForeground above).
            [self openLocationServicesSystemSettings];
            // Re-show with raiseSystemSettings:YES: System Settings has now been navigated to the
            // Location Services page, so the re-shown alert's poll should bring it back to the front.
            [self presentLocationServicesWaitAlertRaisingSystemSettings:YES completion:completion];
            return;
        }

        // Skip pressed or authorization granted (auto-dismiss): restore the kiosk mode (if it was
        // downgraded for this dialog) and resume.
        [self restoreKioskModeAfterPermissionDialog];
        if (completion) {
            completion();
        }
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))handler];
}

- (void) openLocationServicesSettings:(id)sender
{
    [self openLocationServicesSystemSettings];
}

- (void) locationManagerDidChangeAuthorization:(CLLocationManager *)manager
{
    if (@available(macOS 11.0, *)) {
        CLAuthorizationStatus status = manager.authorizationStatus;
        DDLogInfo(@"Location Services authorization changed to: %d", (int)status);

        if (_resolvingInitialLocationAuth) {
            // First authoritative status for the startup request: decide here rather than from
            // the unreliable synchronous read in -requestLocationServicesAuthorization…
            [self resolveInitialLocationAuthWithStatus:status];
            return;
        }

        if (status == kCLAuthorizationStatusNotDetermined) {
            // Still waiting for the user to respond to the system prompt - do nothing yet
            return;
        }

        [manager stopUpdatingLocation];

        if (status == kCLAuthorizationStatusDenied ||
            status == kCLAuthorizationStatusRestricted) {
            if (!_waitingForLocationAuth) {
                // Denied outside of initial startup (e.g. while reconfiguring)
                [self showLocationServicesDeniedAlert];
            }
            // During startup, the waiting dialog (showStartupLocationServicesDeniedAlert) is
            // already shown; its poll and completion handler drive startup continuation.
        }
        // When authorized during startup, the waiting dialog's poll detects it and continues startup.
    }
}

- (void) locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations
{
    // We don't need actual location data, just the authorization for WiFi SSID access
}

- (void) locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error
{
    if ([error.domain isEqualToString:kCLErrorDomain] && error.code == kCLErrorDenied) {
        // Expected when Location Services is denied - WiFi network names will be unavailable
        DDLogInfo(@"Location Services denied - WiFi network names will be unavailable");
        return;
    }
    DDLogDebug(@"Location manager error: %@", error.localizedDescription);
}


- (void) startWiFiMonitoringWithDelegate:(id)delegate
{
    [self.wifiController addDelegate:delegate];
    [self.wifiController startMonitoringWiFi];
}


#pragma mark - SEBDockItemWiFiDelegate

- (void) wifiButtonPressed:(id)sender
{
    NSMenu *wifiMenu = [self buildWiFiMenu];
    NSView *senderView = (NSView *)sender;
    NSPoint menuLocation = NSMakePoint(0, senderView.frame.size.height);
    NSEvent *popupEvent = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                             location:[senderView convertPoint:menuLocation toView:nil]
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:senderView.window.windowNumber
                                              context:nil
                                          eventNumber:0
                                           clickCount:1
                                             pressure:1.0];
    [NSMenu popUpContextMenu:wifiMenu withEvent:popupEvent forView:senderView];
}


- (NSMenu *) buildWiFiMenu
{
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Wi-Fi"];

    // Header: "Wi-Fi"
    NSMenuItem *headerItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Wi-Fi", nil) action:nil keyEquivalent:@""];
    headerItem.attributedTitle = [[NSAttributedString alloc] initWithString:NSLocalizedString(@"Wi-Fi", nil)
                                                                attributes:@{NSFontAttributeName: [NSFont boldSystemFontOfSize:13]}];
    headerItem.enabled = NO;
    [menu addItem:headerItem];

    CWInterface *interface = [self.wifiController currentInterface];
    NSString *currentSSID = interface.ssid;

    // Check if Location Services authorization is missing (SSID nil despite being connected)
    BOOL locationServicesNeeded = NO;
    if (!currentSSID && interface && interface.powerOn && interface.interfaceMode == kCWInterfaceModeStation) {
        locationServicesNeeded = YES;
    }

    // Current network with checkmark
    if (currentSSID) {
        NSMenuItem *currentNetworkItem = [[NSMenuItem alloc] initWithTitle:currentSSID action:nil keyEquivalent:@""];
        currentNetworkItem.state = NSControlStateValueOn;
        NSString *signalIconName = [SEBWiFiController iconNameForRSSI:interface.rssiValue connected:YES];
        NSImage *signalIcon = [NSImage imageNamed:signalIconName];
        if (signalIcon) {
            signalIcon = [signalIcon copy];
            signalIcon.size = NSMakeSize(16, 16);
            currentNetworkItem.image = signalIcon;
        }
        currentNetworkItem.enabled = NO;
        [menu addItem:currentNetworkItem];
    } else if (locationServicesNeeded) {
        NSMenuItem *connectedItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Connected (network name unavailable)", nil) action:nil keyEquivalent:@""];
        connectedItem.enabled = NO;
        [menu addItem:connectedItem];
    } else {
        NSMenuItem *notConnectedItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Not Connected", nil) action:nil keyEquivalent:@""];
        notConnectedItem.enabled = NO;
        [menu addItem:notConnectedItem];
    }

    [menu addItem:[NSMenuItem separatorItem]];

    if (locationServicesNeeded) {
        // Location Services not authorized: show explanation and action item instead of empty network lists
        NSString *explanation;
        // The menu bar is always hidden, so Wi-Fi network names are shown in the SEB Dock and
        // Location Services must be granted in System Settings after closing SEB.
        explanation = [NSString stringWithFormat:NSLocalizedString(@"Location Services access is required to display Wi-Fi network names. Grant access in System Settings / Privacy & Security / Location Services after closing %@.", nil), SEBShortAppName];
        NSMenuItem *explanationItem = [[NSMenuItem alloc] initWithTitle:explanation action:nil keyEquivalent:@""];
        explanationItem.enabled = NO;
        [menu addItem:explanationItem];
    } else {

        // Use cached scan results for instant menu display (avoids blocking the main thread)
        CWInterface *wifiInterface = [self.wifiController currentInterface];
        NSSet<CWNetwork *> *networks = wifiInterface ? [wifiInterface cachedScanResults] : nil;

        // Get known/preferred network SSIDs
        NSMutableSet<NSString *> *knownSSIDs = [NSMutableSet set];
        CWConfiguration *config = interface.configuration;
        if (config) {
            for (CWNetworkProfile *profile in config.networkProfiles) {
                if (profile.ssid) {
                    [knownSSIDs addObject:profile.ssid];
                }
            }
        }

        // Separate networks into known and other
        NSMutableArray<CWNetwork *> *knownNetworks = [NSMutableArray array];
        NSMutableArray<CWNetwork *> *otherNetworks = [NSMutableArray array];
        NSMutableSet<NSString *> *seenSSIDs = [NSMutableSet set];

        // Sort by signal strength (strongest first)
        NSArray<CWNetwork *> *sortedNetworks = [networks.allObjects sortedArrayUsingComparator:^NSComparisonResult(CWNetwork *n1, CWNetwork *n2) {
            return [@(n2.rssiValue) compare:@(n1.rssiValue)];
        }];

        for (CWNetwork *network in sortedNetworks) {
            NSString *ssid = network.ssid;
            if (!ssid || ssid.length == 0 || [ssid isEqualToString:currentSSID]) continue;
            if ([seenSSIDs containsObject:ssid]) continue;
            [seenSSIDs addObject:ssid];

            if ([knownSSIDs containsObject:ssid]) {
                [knownNetworks addObject:network];
            } else {
                [otherNetworks addObject:network];
            }
        }

        // Known Networks submenu
        if (knownNetworks.count > 0) {
            NSMenuItem *knownItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Known Networks", nil) action:nil keyEquivalent:@""];
            NSMenu *knownSubmenu = [[NSMenu alloc] initWithTitle:@"Known Networks"];
            for (CWNetwork *network in knownNetworks) {
                NSMenuItem *networkItem = [self menuItemForNetwork:network];
                [knownSubmenu addItem:networkItem];
            }
            knownItem.submenu = knownSubmenu;
            [menu addItem:knownItem];
        }

        // Other Networks submenu
        if (otherNetworks.count > 0) {
            NSMenuItem *otherItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Other Networks", nil) action:nil keyEquivalent:@""];
            NSMenu *otherSubmenu = [[NSMenu alloc] initWithTitle:@"Other Networks"];
            for (CWNetwork *network in otherNetworks) {
                NSMenuItem *networkItem = [self menuItemForNetwork:network];
                [otherSubmenu addItem:networkItem];
            }
            otherItem.submenu = otherSubmenu;
            [menu addItem:otherItem];
        }

        if (knownNetworks.count == 0 && otherNetworks.count == 0) {
            NSMenuItem *noNetworksItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"No networks found", nil) action:nil keyEquivalent:@""];
            noNetworksItem.enabled = NO;
            [menu addItem:noNetworksItem];
        }
    }

    return menu;
}


- (NSMenuItem *) menuItemForNetwork:(CWNetwork *)network
{
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:network.ssid ?: @""
                                                 action:@selector(connectToSelectedNetwork:)
                                          keyEquivalent:@""];
    item.target = self;
    item.representedObject = network;

    NSString *signalIconName = [SEBWiFiController iconNameForRSSI:network.rssiValue connected:YES];
    NSImage *signalIcon = [NSImage imageNamed:signalIconName];
    if (signalIcon) {
        signalIcon = [signalIcon copy];
        signalIcon.size = NSMakeSize(16, 16);
        item.image = signalIcon;
    }

    return item;
}


- (void) connectToSelectedNetwork:(NSMenuItem *)menuItem
{
    CWNetwork *network = menuItem.representedObject;
    if (!network) return;
    NSString *ssid = network.ssid;

    DDLogInfo(@"Attempting to connect to WiFi network: %@", ssid);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{

        // 1. Try to retrieve a previously saved password from SEB's own keychain
        NSString *savedPassword = [self savedWiFiPasswordForSSID:ssid];
        if (savedPassword) {
            NSError *error = nil;
            BOOL success = [self.wifiController connectToNetwork:network password:savedPassword error:&error];
            if (success) {
                DDLogInfo(@"Connected to %@ using saved password", ssid);
                return;
            }
            DDLogDebug(@"WiFi connection with saved password failed: %@", error.localizedDescription);
            // Saved password may be outdated, remove it
            [self removeSavedWiFiPasswordForSSID:ssid];
        }

        // 2. Try to retrieve the password from the system keychain.
        //    Skip in AAC mode: the system keychain authorization dialog would be hidden behind AAC.
        if (!self->_isAACEnabled) {
            NSString *systemPassword = [self findSystemKeychainWiFiPasswordForSSID:ssid];
            if (systemPassword) {
                NSError *error = nil;
                BOOL success = [self.wifiController connectToNetwork:network password:systemPassword error:&error];
                if (success) {
                    DDLogInfo(@"Connected to %@ using system keychain password", ssid);
                    // Save to SEB's own keychain so we don't need authorization next time
                    [self saveWiFiPassword:systemPassword forSSID:ssid];
                    return;
                }
                DDLogDebug(@"WiFi connection with system keychain password failed: %@", error.localizedDescription);
            }
        } else {
            DDLogDebug(@"Skipping system keychain lookup in AAC mode (authorization dialog would be hidden)");
        }

        // 3. Prompt for password as last resort (must be on main thread)
        DDLogInfo(@"Prompting user for WiFi password for %@", ssid);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self promptForWiFiPassword:network];
        });
    });
}

- (NSString *) findSystemKeychainWiFiPasswordForSSID:(NSString *)ssid
{
    if (!ssid) return nil;

    SecKeychainRef systemKeychain = NULL;
    OSStatus status = SecKeychainOpen("/Library/Keychains/System.keychain", &systemKeychain);
    if (status != errSecSuccess) {
        DDLogDebug(@"Failed to open system keychain: OSStatus %d", (int)status);
        return nil;
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: ssid,
        (__bridge id)kSecAttrDescription: @"AirPort network password",
        (__bridge id)kSecMatchSearchList: @[(__bridge id)systemKeychain],
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };

    CFTypeRef result = NULL;
    status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    CFRelease(systemKeychain);

    if (status == errSecSuccess && result) {
        NSData *passwordData = (__bridge_transfer NSData *)result;
        NSString *password = [[NSString alloc] initWithData:passwordData encoding:NSUTF8StringEncoding];
        if (password.length > 0) {
            DDLogDebug(@"Retrieved WiFi password from system keychain for %@", ssid);
            return password;
        }
    }

    DDLogDebug(@"System keychain lookup failed for %@ (OSStatus %d)", ssid, (int)status);
    return nil;
}

#pragma mark - WiFi Password Keychain Storage

static NSString * const kSEBWiFiKeychainService = @"org.safeexambrowser.SEB.wifi";

- (NSString *) savedWiFiPasswordForSSID:(NSString *)ssid
{
    if (!ssid) return nil;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kSEBWiFiKeychainService,
        (__bridge id)kSecAttrAccount: ssid,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result) {
        NSData *passwordData = (__bridge_transfer NSData *)result;
        NSString *password = [[NSString alloc] initWithData:passwordData encoding:NSUTF8StringEncoding];
        DDLogDebug(@"Found saved WiFi password for %@", ssid);
        return password;
    }
    return nil;
}

- (void) saveWiFiPassword:(NSString *)password forSSID:(NSString *)ssid
{
    if (!ssid || !password) return;

    // Remove any existing entry first
    [self removeSavedWiFiPasswordForSSID:ssid];

    NSDictionary *attributes = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kSEBWiFiKeychainService,
        (__bridge id)kSecAttrAccount: ssid,
        (__bridge id)kSecValueData: [password dataUsingEncoding:NSUTF8StringEncoding],
        (__bridge id)kSecAttrLabel: [NSString stringWithFormat:@"SEB WiFi: %@", ssid]
    };
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)attributes, NULL);
    if (status == errSecSuccess) {
        DDLogDebug(@"Saved WiFi password for %@", ssid);
    } else {
        DDLogWarn(@"Failed to save WiFi password for %@ (OSStatus %d)", ssid, (int)status);
    }
}

- (void) removeSavedWiFiPasswordForSSID:(NSString *)ssid
{
    if (!ssid) return;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kSEBWiFiKeychainService,
        (__bridge id)kSecAttrAccount: ssid
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
}


- (void) promptForWiFiPassword:(CWNetwork *)network
{
    NSAlert *modalAlert = [self newAlert];
    [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"Enter password for \"%@\"", nil), network.ssid]];
    [modalAlert setAlertStyle:NSAlertStyleInformational];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Join", nil)];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", nil)];

    NSSecureTextField *passwordField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    passwordField.placeholderString = NSLocalizedString(@"Password", nil);
    modalAlert.accessoryView = passwordField;
    [modalAlert.window makeFirstResponder:passwordField];

    void (^wifiPasswordHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
        [self removeAlertWindow:modalAlert.window];
        if (answer == NSAlertFirstButtonReturn) {
            NSString *password = passwordField.stringValue;
            NSError *connectError = nil;
            BOOL success = [self.wifiController connectToNetwork:network password:password error:&connectError];
            if (success) {
                // Save password so the user won't be prompted again for this network
                [self saveWiFiPassword:password forSSID:network.ssid];
                DDLogInfo(@"Connected to %@ and saved password", network.ssid);
            } else {
                DDLogError(@"WiFi connection with password failed: %@", connectError.localizedDescription);
            }
        }
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))wifiPasswordHandler];
}


- (void) didSelectExamWithExamId:(NSString *)examId url:(NSString *)url
{
    [self.serverController examSelected:examId url:url];
}


- (void) storeNewSEBSettingsFromData:(NSData *)configData
{
    [self storeNewSEBSettings:configData forEditing:NO forceConfiguringClient:NO showReconfiguredAlert:NO callback:self selector:@selector(storeNewSEBSettingsSuccessful:)];
}


- (NSString * _Nullable)appSignatureKey {
    return [self.browserController.appSignatureKey base16String];
}


- (void)didReceiveExamSalt:(NSString * _Nonnull)examSalt connectionToken:(NSString * _Nonnull)connectionToken{
    if (examSalt.length > 0) {
        self.browserController.examSalt = [NSData dataWithBase16String:examSalt];
        self.browserController.connectionToken = connectionToken;
    } else {
        self.browserController.examSalt = nil;
        self.browserController.connectionToken = nil;
    }
}


- (void)didReceiveServerBEK:(NSString * _Nonnull)serverBEK {
    if (serverBEK.length > 0) {
        self.browserController.serverBrowserExamKey = [NSData dataWithBase16String:serverBEK];
    } else {
        self.browserController.serverBrowserExamKey = nil;
    }
}


- (void) loginToExam:(NSString *)url
{
    NSURL *examURL = [NSURL URLWithString:url];
    self.sessionState.sebServerExamStartURL = examURL;
    DDLogDebug(@"Session state: sebServerExamURL = %@", self.sessionState.sebServerExamStartURL);
    [self.browserController openMainBrowserWindowWithStartURL:examURL];
    [self persistSecureExamStartURL:url configKey:self.configKey];
    _sessionRunning = YES;
}


- (void) didEstablishSEBServerConnection
{
    _establishingSEBServerConnection = NO;
    _startingExamFromSEBServer = NO;
    _sebServerConnectionEstablished = YES;
}


// ScreenProctoringDelegate: the connection to the screen proctoring server failed.
// For a fatal failure we don't let the session silently continue unmonitored:
// alert the user and offer to retry connecting or quit the session.
- (void) screenProctoringDidFailWithError:(NSError *)error fatal:(BOOL)fatal
{
    DDLogError(@"Screen proctoring connection did fail with error: %@ (fatal: %d)", error.userInfo[NSDebugDescriptionErrorKey] ?: error.localizedDescription, fatal);
    if (!fatal) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *localizedRecoverySuggestion = error.userInfo[NSLocalizedRecoverySuggestionErrorKey];
        if (localizedRecoverySuggestion.length == 0) {
            localizedRecoverySuggestion = NSLocalizedString(@"Contact your exam administrator", @"");
        }
        NSString *description = error.userInfo[NSLocalizedDescriptionKey];
        if (description.length == 0) {
            description = error.localizedDescription;
        }
        NSString *informativeText = [NSString stringWithFormat:@"%@\n%@", description, localizedRecoverySuggestion];
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"Screen Proctoring Connection Failed", @"")];
        [modalAlert setInformativeText:informativeText];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
        [modalAlert addButtonWithTitle:!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Quit Session", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^screenProctoringFailedHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            switch (answer) {
                case NSAlertFirstButtonReturn:
                {
                    DDLogInfo(@"Screen proctoring connection failed: user selected Retry");
                    [self.screenProctoringController retryConnectingToScreenProctoringServer];
                    break;
                }
                default:
                {
                    DDLogInfo(@"Screen proctoring connection failed: user selected Quit");
                    [self sessionQuitRestart:NO];
                    break;
                }
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))screenProctoringFailedHandler];
    });
}

- (void) didFailWithError:(NSError *)error fatal:(BOOL)fatal
{
    BOOL optionallyAttemptFallback = fatal && !_startingExamFromSEBServer && !_sebServerConnectionEstablished;
    DDLogError(@"SEB Server connection did fail with error: %@%@", [error.userInfo objectForKey:NSDebugDescriptionErrorKey], optionallyAttemptFallback ? @", optionally attempt failback" : @" This is a non-fatal error, no fallback necessary.");
    NSString *localizedRecoverySuggestion = [error.userInfo objectForKey:NSLocalizedRecoverySuggestionErrorKey];
    if (localizedRecoverySuggestion.length == 0) {
        localizedRecoverySuggestion = NSLocalizedString(@"Contact your exam administrator", comment: "");
    }
    NSString *informativeText = [NSString stringWithFormat:@"%@\n%@", [error.userInfo objectForKey:NSLocalizedDescriptionKey], localizedRecoverySuggestion];
    if (optionallyAttemptFallback) {
        if (!self.serverController.fallbackEnabled) {
            DDLogError(@"Aborting SEB Server connection as fallback isn't enabled");
            [self closeServerViewWithCompletion:^{
                NSAlert *modalAlert = [self newAlert];
                [modalAlert setMessageText:NSLocalizedString(@"Connection to SEB Server Failed", @"")];
                [modalAlert setInformativeText:informativeText];
                [modalAlert addButtonWithTitle:!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Quit Session", @"")];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
                [modalAlert setAlertStyle:NSAlertStyleCritical];
                void (^closeServerViewHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch(answer)
                    {
                        case NSAlertFirstButtonReturn:
                        {
                            [self closeServerViewAndRestart:self];
                            break;
                        }
                        default:
                            DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Retrying to connect to SEB Server.", (long)answer);
                        case NSAlertSecondButtonReturn:
                        {
                            self.establishingSEBServerConnection = NO;
                            [self startExamWithFallback:NO];
                            break;
                        }
                    }
                };
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))closeServerViewHandler];
            }];
            return;;
        } else {
            [self closeServerViewWithCompletion:^{
                DDLogInfo(@"Server connection failed: Querying user if fallback should be used");
                NSAlert *modalAlert = [self newAlert];
                [modalAlert setMessageText:NSLocalizedString(@"Connection to SEB Server Failed: Fallback Option", @"")];
                [modalAlert setInformativeText:informativeText];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Fallback", @"")];
                [modalAlert addButtonWithTitle:!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Quit Session", @"")];
                [modalAlert setAlertStyle:NSAlertStyleCritical];
                void (^closeServerViewHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch(answer)
                    {
                        default:
                            DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Retrying to connect to SEB Server.", (long)answer);
                        case NSAlertFirstButtonReturn:
                        {
                            DDLogInfo(@"User selected Retry option");
                            self.establishingSEBServerConnection = NO;
                            [self startExamWithFallback:NO];
                            break;
                        }
                        case NSAlertSecondButtonReturn:
                        {
                            DDLogInfo(@"User selected Fallback option");
                            NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
                            NSString *sebServerFallbackPasswordHash = [preferences secureStringForKey:@"org_safeexambrowser_SEB_sebServerFallbackPasswordHash"];
                            // If SEB Server fallback password is set, then restrict fallback
                            if (sebServerFallbackPasswordHash.length != 0) {
                                DDLogInfo(@"%s Displaying SEB Server fallback password alert", __FUNCTION__);
                                [self showEnterPasswordDialog:NSLocalizedString(@"Enter SEB Server fallback password:", @"") modalForWindow:self.browserController.mainBrowserWindow pseudoModal:NO windowTitle:@""];
                                NSString *password = [self.enterPassword stringValue];
                                
                                SEBKeychainManager *keychainManager = [[SEBKeychainManager alloc] init];
                                if (password.length > 0 && [keychainManager hashedString:sebServerFallbackPasswordHash matchesPassword:password]) {
                                    DDLogInfo(@"Correct SEB Server fallback password entered");
                                    DDLogInfo(@"Open startURL as SEB Server fallback");
                                    self.establishingSEBServerConnection = NO;
                                    [self startExamWithFallback:YES];

                                } else {
                                    DDLogInfo(@"%@ SEB Server fallback password entered", password.length > 0 ? @"Wrong" : @"No");
                                    NSAlert *modalAlert = [self newAlert];
                                    [modalAlert setMessageText:password.length > 0 ? NSLocalizedString(@"Wrong SEB Server Fallback Password entered", @"") : NSLocalizedString(@"No SEB Server Fallback Password entered", @"")];
                                    [modalAlert setInformativeText:NSLocalizedString(@"If you don't enter the correct SEB Server fallback password, then you cannot invoke fallback.", @"")];
                                    [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                                    [modalAlert setAlertStyle:NSAlertStyleWarning];
                                    void (^wrongPasswordEnteredOK)(NSModalResponse) = ^void (NSModalResponse answer) {
                                        [self removeAlertWindow:modalAlert.window];
                                        [self didFailWithError:error fatal:fatal];
                                    };
                                    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))wrongPasswordEnteredOK];
                                }
                            } else {
                                DDLogInfo(@"Open startURL as SEB Server fallback");
                                self.establishingSEBServerConnection = NO;
                                [self startExamWithFallback:YES];
                            }
                            break;
                        }
                        case NSAlertThirdButtonReturn:
                        {
                            DDLogInfo(@"User selected Quit option");
                            [self closeServerViewAndRestart:self];
                            break;
                        }
                    }
                };
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))closeServerViewHandler];
            }];
            return;
        }
    }
}


- (void) closeServerViewAndRestart:(id)sender
{
    [self closeServerViewWithCompletion:^{
        [self sessionQuitRestart:NO];
    }];
}


- (void) closeServerViewWithCompletion:(void (^)(void))completion
{
    [self closeServerView];
    completion();
}


- (void) serverSessionQuitRestart:(BOOL)restart
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    self.establishingSEBServerConnection = NO;
    if (_sebServerViewDisplayed) {
        [self closeServerView];
    }
    // Check if Preferences are currently open
    if (self.settingsOpen) {
        // Close Preferences
        [self closePreferencesWindow];
    }
    [self sessionQuitRestart:restart];
}


- (void) didCloseSEBServerConnectionRestart:(BOOL)restart
{
    _establishingSEBServerConnection = NO;
    if (restart) {
        [self requestedRestart];
    } else {
        [self quitSEBOrSession];
    }
}


- (void) examineCookies:(NSArray<NSHTTPCookie *>*)cookies forURL:(NSURL *)url
{
    if (_establishingSEBServerConnection) {
        [self.serverController examineCookies:cookies forURL:url];
    }
}


- (void) examineHeaders:(NSDictionary<NSString *,NSString *>*)headerFields forURL:(NSURL *)url
{
    [self.serverController examineHeaders:headerFields forURL:url];
}


- (void) shouldStartLoadFormSubmittedURL:(NSURL *)url
{
    if (_establishingSEBServerConnection) {
        [self.serverController shouldStartLoadFormSubmittedURL:url];
    }
}


#pragma mark - Remote Proctoring

- (void) openZoomView
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    if (@available(iOS 11.0, *)) {
        self.previousSessionZoomEnabled = YES;
        
        // Initialize Zoom settings
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        _zoomReceiveAudio = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomReceiveAudio"];
        _zoomReceiveVideo = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomReceiveVideo"];
        _zoomSendAudio = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomSendAudio"];
        _zoomSendVideo = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomSendVideo"];
        _remoteProctoringViewShowPolicy = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_remoteProctoringViewShow"];
    }
}

- (void) proctoringInstructionWithAttributes:(NSDictionary *)attributes
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    NSString *serviceType = attributes[@"service-type"];
    DDLogInfo(@"%s: Service type: %@", __FUNCTION__, serviceType);
    
    if ([serviceType isEqualToString:proctoringServiceTypeScreenProctoring]) {
        NSString *instructionConfirm = attributes[@"instruction-confirm"];
        if (![instructionConfirm isEqualToString:self.serverController.sebServerController.pingInstruction]) {
            self.serverController.sebServerController.pingInstruction = instructionConfirm;
            if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"]) {
                [self.screenProctoringController proctoringInstructionWithAttributes:attributes];
            } else {
                DDLogError(@"%s: Received Screen Proctoring JOIN instruction, despite screen proctoring not being enabled in SEB Settings, ignoring it!", __FUNCTION__);
            }
        }
    } else {
        DDLogError(@"%s: Cannot execute proctoring instruction, unknown Service Type in attributes %@!", __FUNCTION__, attributes);
    }
}

- (void) reconfigureWithAttributes:(NSDictionary *)attributes
{
    DDLogDebug(@"%s: attributes: %@", __FUNCTION__, attributes);
}

- (void) lockSEBWithAttributes:(NSDictionary *)attributes
{
    DDLogDebug(@"%s: attributes: %@", __FUNCTION__, attributes);
    NSString *message = attributes[@"message"];
    [[NSNotificationCenter defaultCenter]
     postNotificationName:@"lockSEB" object:self userInfo:@{@"lockReason" : message ? message : [NSString stringWithFormat:NSLocalizedString(@"%@ was locked by SEB Server. Please contact your exam support.", @""), SEBShortAppName]}];
}

- (void) confirmNotificationWithAttributes:(NSDictionary *)attributes
{
    DDLogDebug(@"%s: attributes: %@", __FUNCTION__, attributes);
    NSString *notificationType = attributes[@"type"];
    NSNumber *notificationIDNumber = [attributes objectForKey:@"id"];
    
    if ([notificationType isEqualToString:@"raisehand"]) {
        if (_raiseHandRaised && raiseHandUID == notificationIDNumber.integerValue) {
            [self toggleRaiseHandLoweredByServer:YES];
        }
    }
    
    if ([notificationType isEqualToString:@"lockscreen"]) {
        if (self.sebServerPendingLockscreenEvents.count > 0) {
#ifdef DEBUG
        DDLogDebug(@"sebServerPendingLockscreenEvents: %@", self.sebServerPendingLockscreenEvents);
#endif
            NSInteger notificationID = notificationIDNumber.integerValue;
            for (NSUInteger index = 0 ; index < self.sebServerPendingLockscreenEvents.count ; ++index) {
                if (self.sebServerPendingLockscreenEvents[index].integerValue == notificationID) {
                    [self.sebServerPendingLockscreenEvents removeObjectAtIndex:index];
                }
            }
    #ifdef DEBUG
            DDLogDebug(@"sebServerPendingLockscreenEvents after removing notificationID %@: %@", notificationIDNumber, self.sebServerPendingLockscreenEvents);
    #endif
            if (self.sebServerPendingLockscreenEvents.count == 0) {
                DDLogInfo(@"No pending lock screen events, closing lockdown windows invoked by SEB Server");
                [self closeLockdownWindowsAllowOverride:NO];
            }
        }
    }
}


- (void) stopProctoringWithCompletion:(void (^)(void))completionHandler
{
    if (_screenProctoringController) {
        [_screenProctoringController closeSessionWithCompletionHandler:^{
            self->_screenProctoringController = nil;
            completionHandler();
        }];
        return;
    }
    completionHandler();
}


- (void) proctoringFailedWithErrorMessage:(NSString *)errorMessage
{
    [[NSNotificationCenter defaultCenter]
     postNotificationName:@"proctoringFailed" object:self userInfo:@{NSLocalizedFailureReasonErrorKey : errorMessage}];
}


- (void) toggleProctoringViewVisibility
{
    DDLogDebug(@"%s", __FUNCTION__);
}


- (void) setProctoringViewButtonState:(remoteProctoringButtonStates)remoteProctoringButtonState
{
    [self setProctoringViewButtonState:remoteProctoringButtonState userFeedback:YES];
}


- (void) setProctoringViewButtonState:(remoteProctoringButtonStates)remoteProctoringButtonState
                         userFeedback:(BOOL)userFeedback
{
    NSImage *remoteProctoringButtonImage;
    NSColor *remoteProctoringButtonTintColor;
    switch (remoteProctoringButtonState) {
        case remoteProctoringButtonStateNormal:
//            remoteProctoringButtonImage = ProctoringIconNormalState;
            remoteProctoringButtonTintColor = ProctoringIconColorNormalState;
//            _sebViewController.proctoringStateIcon = ProctoringBadgeNormalState;
            break;
            
        case remoteProctoringButtonStateWarning:
//            remoteProctoringButtonImage = ProctoringIconWarningState;
            remoteProctoringButtonTintColor = ProctoringIconColorWarningState;
//            _sebViewController.proctoringStateIcon = ProctoringBadgeWarningState;
            break;
            
        case remoteProctoringButtonStateError:
//            remoteProctoringButtonImage = ProctoringIconErrorState;
            remoteProctoringButtonTintColor = ProctoringIconColorErrorState;
//            _sebViewController.proctoringStateIcon = ProctoringBadgeErrorState;
            break;
            
        case remoteProctoringButtonStateAIInactive:
            if (@available(macOS 10.14, *)) {
                _dockButtonProctoringView.image.template = YES;
                remoteProctoringButtonTintColor = ProctoringIconColorNormalState;
            } else {
                remoteProctoringButtonImage = ProctoringIconAIInactiveState;
            }
//            _sebViewController.proctoringStateIcon = nil;
            break;
            
        default:
            if (@available(macOS 10.14, *)) {
                remoteProctoringButtonImage.template = NO;
                remoteProctoringButtonTintColor = nil;
            } else {
                remoteProctoringButtonImage = ProctoringIconDefaultState;
            }
//            _sebViewController.proctoringStateIcon = nil;
            break;
    }
    if (userFeedback) {
        if (@available(macOS 10.14, *)) {
            _dockButtonProctoringView.contentTintColor = remoteProctoringButtonTintColor;
        } else {
            _dockButtonProctoringView.image = remoteProctoringButtonImage;
        }
    }
}


#pragma mark - Raise Hand Feature

- (void) toggleRaiseHand
{
    [self toggleRaiseHandLoweredByServer:NO];
}

- (void) toggleRaiseHandLoweredByServer:(BOOL)loweredByServer
{
    DDLogInfo(@"%s", __FUNCTION__);
    
    if (_raiseHandRaised) {
        _raiseHandRaised = NO;
        _dockButtonRaiseHand.image = RaisedHandIconDefaultState;
        if (@available(macOS 10.14, *)) {
            _dockButtonRaiseHand.contentTintColor = RaisedHandIconColorDefaultState;
        }
        if (!loweredByServer) {
            [self.serverController sendLowerHandNotificationWithUID:raiseHandUID];
        }
        
    } else {
        if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_raiseHandButtonAlwaysPromptMessage"]) {
            [self showEnterRaiseHandMessageWindow];
        } else {
            [self raiseHand];
        }
    }
}

- (void) raiseHand
{
    if (!_raiseHandRaised) {
        _raiseHandRaised = YES;
        _dockButtonRaiseHand.image = RaisedHandIconRaisedState;
        if (@available(macOS 10.14, *)) {
            _dockButtonRaiseHand.contentTintColor = RaisedHandIconColorRaisedState;
        }
        raiseHandUID = [self.serverController sendRaiseHandNotificationWithMessage:raiseHandNotification];
        raiseHandNotification = @"";
    }
}


- (void) showEnterRaiseHandMessageWindow
{
    if (!_raiseHandRaised) {
        NSWindow *windowToShowModalFor;

        if (@available(macOS 12.0, *)) {
        } else {
            if (@available(macOS 11.0, *)) {
                if (_isAACEnabled || _wasAACEnabled) {
                    windowToShowModalFor = self.browserController.mainBrowserWindow;
                }
            }
        }

        // Explicitly set elevated window level as NSWindow setLevel: swizzle
        // may not work reliably after AAC to SEB kiosk mode transition
        if (!windowToShowModalFor) {
            [_enterRaiseHandMessageWindow newSetLevel:NSMainMenuWindowLevel+6];
        }
        [NSApp beginSheet: _enterRaiseHandMessageWindow
           modalForWindow: windowToShowModalFor
            modalDelegate: nil
           didEndSelector: nil
              contextInfo: nil];
        [NSApp runModalForWindow: _enterRaiseHandMessageWindow];
        // Dialog is up here.
        [NSApp endSheet: _enterRaiseHandMessageWindow];
        self.raiseHandMessageTextField.stringValue = @"";
        [_enterRaiseHandMessageWindow orderOut: self];
        [self removeAlertWindow:_enterRaiseHandMessageWindow];
        if (raiseHandNotification) {
            [self raiseHand];
        }
    }
}


- (IBAction)sendEnteredRaiseHandMessage:(id)sender
{
    raiseHandNotification = self.raiseHandMessageTextField.stringValue;
    [NSApp stopModal];
}

- (IBAction)cancelEnteringRaiseHandMessage:(id)sender
{
    raiseHandNotification = nil;
    [NSApp stopModal];
}


#pragma mark - Screen Proctoring Delegate Methods

- (NSDictionary<NSString *,NSString *>*) getScreenProctoringMetadataActiveAppWindow
{
    NSString *activeBrowserWindowTitle; // = self.browserController.activeBrowserWindowTitle;

    // Get the process ID of the frontmost application.
    NSRunningApplication* app = [[NSWorkspace sharedWorkspace]
                                 frontmostApplication];
    pid_t pid = [app processIdentifier];
    
    // See if we have accessibility permissions, and if not, prompt the user to
    // visit System Preferences.
    NSDictionary *options = @{(id)CFBridgingRelease(kAXTrustedCheckOptionPrompt): @YES};
    Boolean appHasPermission = AXIsProcessTrustedWithOptions(
                                                             (__bridge CFDictionaryRef)options);
    if (!appHasPermission) {
        // we don't have accessibility permissions
        DDLogError(@"SEB is not trusted in Privacy / Accessibility, cannot read title of frontmost windows!");
    } else {
        // Get the accessibility element corresponding to the frontmost application.
        AXUIElementRef appElem = AXUIElementCreateApplication(pid);
        if (!appElem) {
            return nil;
        }
        
        // Get the accessibility element corresponding to the frontmost window
        // of the frontmost application.
        AXUIElementRef window = NULL;
        if (AXUIElementCopyAttributeValue(appElem,
                                          kAXFocusedWindowAttribute, (CFTypeRef*)&window) != kAXErrorSuccess) {
            CFRelease(appElem);
            return nil;
        } else {
            // Finally, get the title of the frontmost window.
            CFStringRef title = NULL;
            AXError result = AXUIElementCopyAttributeValue(window, kAXTitleAttribute,
                                                           (CFTypeRef*)&title);
            
            // At this point, we don't need window and appElem anymore.
            CFRelease(window);
            CFRelease(appElem);
            
            if (result == kAXErrorSuccess) {
                activeBrowserWindowTitle = CFBridgingRelease(title);
            }
        }
    }

    NSString *activeAppInfo = [NSString stringWithFormat:@"%@ (Bundle ID: %@, Path: %@)", app.localizedName, app.bundleIdentifier, app.bundleURL.path];
    
    if (activeBrowserWindowTitle == nil) {
        activeBrowserWindowTitle = @"";
    }
    
    if (sebPID == pid) {
        activeBrowserWindowTitle = [self.browserController windowTitleByRemovingSEBVersionString:activeBrowserWindowTitle];
    }
    
    NSDictionary *activeAppWindowMetadata = @{@"activeApp": activeAppInfo, @"activeWindow": activeBrowserWindowTitle};
    return activeAppWindowMetadata;
}


- (NSString *) getScreenProctoringMetadataURL
{
    return self.browserController.activeBrowserWindow.currentURL.absoluteString;
}

- (NSString *) getScreenProctoringMetadataBrowser
{
    return self.browserController.openWebpagesTitlesString;
}

- (ScreenProctoringAACCapturePolicy) screenProctoringAACCapturePolicy
{
    return [[NSUserDefaults standardUserDefaults] secureIntegerForKey:@"org_safeexambrowser_SEB_screenProctoringAACCapturePolicy"];
}

- (NSView *) screenProctoringCaptureView
{
    // Under AAC the system screen capture API (CGWindowListCreateImage) returns
    // black because AAC's capture protection blocks it, so screen proctoring
    // captures SEB's own view hierarchy instead. Provide the active window's view
    // for the ActiveWindow policy (also used as a fallback when AAC is force-enabled
    // but the policy is None, since system capture would be black). For AllWindows
    // the compositor path (screenProctoringCaptureWindows) is used, so return nil
    // here. Outside AAC we return nil so full-screen system capture is used.
    if (!_isAACEnabled) {
        return nil;
    }
    if ([self screenProctoringAACCapturePolicy] == ScreenProctoringAACCapturePolicyAllWindows) {
        return nil;
    }
    // Return the window's frame view (superview of contentView), which includes
    // the window chrome (title bar, toolbar). Fall back to contentView if not available.
    NSView *contentView = self.browserController.activeBrowserWindow.contentView;
    return contentView.superview ?: contentView;
}

- (NSArray<NSWindow *> *) screenProctoringCaptureWindows
{
    // Composite all SEB-owned windows only under AAC with the AllWindows policy.
    // Return them ordered back-to-front for the compositor (NSApp.orderedWindows is
    // front-to-back). All of this app's windows are SEB-owned, so no ownership
    // filtering is needed beyond visibility.
    if (!_isAACEnabled || [self screenProctoringAACCapturePolicy] != ScreenProctoringAACCapturePolicyAllWindows) {
        return nil;
    }
    NSMutableArray<NSWindow *> *windows = [NSMutableArray array];
    NSMutableSet<NSWindow *> *seen = [NSMutableSet set];
    for (NSWindow *window in [NSApp orderedWindows].reverseObjectEnumerator) {
        [self appendScreenProctoringCaptureWindow:window toArray:windows seen:seen];
    }
    // NSAlert windows shown via -runModal (used on macOS 12+, see runModalAlert:
    // conditionallyForWindow:) are application-modal panels that are NOT part of
    // NSApp.orderedWindows, so they would be missing from the composited screen shot.
    // SEB tracks them in _modalAlertWindows; add them on top (they are modal).
    for (NSWindow *alertWindow in _modalAlertWindows) {
        [self appendScreenProctoringCaptureWindow:alertWindow toArray:windows seen:seen];
    }
    return windows;
}

// Appends a window and its child windows / attached sheets to the capture list in
// back-to-front order. Attached sheets and other child windows are NOT included in
// NSApp.orderedWindows, so alerts shown as sheets (via beginSheetModalForWindow:)
// would otherwise be missing from the composited screen shot. Children draw above
// their parent, so they are appended after it.
- (void) appendScreenProctoringCaptureWindow:(NSWindow *)window
                                     toArray:(NSMutableArray<NSWindow *> *)windows
                                        seen:(NSMutableSet<NSWindow *> *)seen
{
    if (!window || [seen containsObject:window]) {
        return;
    }
    [seen addObject:window];
    if (window.isVisible && window.alphaValue > 0 && !window.isMiniaturized) {
        [windows addObject:window];
    }
    for (NSWindow *childWindow in window.childWindows) {
        [self appendScreenProctoringCaptureWindow:childWindow toArray:windows seen:seen];
    }
    if (window.attachedSheet) {
        [self appendScreenProctoringCaptureWindow:window.attachedSheet toArray:windows seen:seen];
    }
}


#pragma mark - Screen Proctoring SPSControllerUIDelegate methods

- (void) updateStatusWithString:(NSString *)string append:(BOOL)append
{
    run_on_ui_thread(^{
        self.dockButtonScreenProctoring.toolTip = string;
    });
}


- (void) screenProctoringButtonAction
{
    DDLogDebug(@"%s", __FUNCTION__);
}


- (void) setScreenProctoringButtonState:(ScreenProctoringButtonStates)screenProctoringButtonState
{
    [self setScreenProctoringButtonState:screenProctoringButtonState userFeedback:YES];
}

- (void) setScreenProctoringButtonState:(ScreenProctoringButtonStates)screenProctoringButtonState
                           userFeedback:(BOOL)userFeedback
{
    run_on_ui_thread(^{
        NSImage *screenProctoringButtonImage;
        NSColor *screenProctoringButtonTintColor;
        DDLogDebug(@"[SEBController setScreenProctoringButtonState: %ld userFeedback: %@]", (long)screenProctoringButtonState, userFeedback ? @"YES" : @"NO");
        switch (screenProctoringButtonState) {
            case ScreenProctoringButtonStateActive:
                self.dockButtonScreenProctoringStateString = NSLocalizedString(@"Screen Proctoring Active",nil);
                self.dockButtonScreenProctoring.toolTip = self.dockButtonScreenProctoringStateString;
                screenProctoringButtonImage = self->ScreenProctoringIconActiveState;
                screenProctoringButtonTintColor = self->ScreenProctoringIconColorActiveState;
                break;
                
            case ScreenProctoringButtonStateActiveWarning:
                screenProctoringButtonImage = self->ScreenProctoringIconActiveWarningState;
                screenProctoringButtonTintColor = self->ScreenProctoringIconColorWarningState;
                break;
                
            case ScreenProctoringButtonStateActiveError:
                screenProctoringButtonImage = self->ScreenProctoringIconActiveErrorState;
                screenProctoringButtonTintColor = self->ScreenProctoringIconColorErrorState;
                break;
                
            case ScreenProctoringButtonStateInactive:
            default:
                self.dockButtonScreenProctoringStateString = NSLocalizedString(@"Screen Proctoring Inactive",nil);
                self.dockButtonScreenProctoring.toolTip = self.dockButtonScreenProctoringStateString;
                screenProctoringButtonImage = self->ScreenProctoringIconInactiveState;
                break;
        }
        if (userFeedback) {
            screenProctoringButtonImage.template = YES;
            self.dockButtonScreenProctoring.image = screenProctoringButtonImage;
            if (@available(macOS 10.14, *)) {
                self.dockButtonScreenProctoring.contentTintColor = screenProctoringButtonTintColor;
            }
        }
    });
}


- (void) setScreenProctoringButtonInfoString:(NSString *)infoString
{
    run_on_ui_thread(^{
        if (infoString.length == 0) {
            self.dockButtonScreenProctoring.toolTip = self.dockButtonScreenProctoringStateString;
        } else {
            self.dockButtonScreenProctoring.toolTip = [NSString stringWithFormat:@"%@ (%@)", self.dockButtonScreenProctoringStateString, infoString];
        }
    });
}


- (void)showTransmittingCachedScreenShotsWindowWithRemainingScreenShots:(NSInteger)remainingScreenShots message:(NSString * _Nullable)message operation:(NSString * _Nullable)operation
{
    run_on_ui_thread(^{
        if (self->_transmittingCachedScreenShotsViewController) {
            [self updateTransmittingCachedScreenShotsWindowWithRemainingScreenShots:self.latestNumberOfCachedScreenShotsWhileClosing message:nil operation:nil totalScreenShots:remainingScreenShots];
        } else {
            self.lockModalWindows = [self fillScreensWithCoveringWindows:coveringWindowModalAlert
                                                            windowLevel:NSScreenSaverWindowLevel
                                                         excludeMenuBar:false];

            NSWindow *transmittingCachedScreenShotsWindow;
            transmittingCachedScreenShotsWindow = [NSWindow windowWithContentViewController:self.transmittingCachedScreenShotsViewController];
            self.transmittingCachedScreenShotsViewController.progressBar.minValue = 0;
            self.transmittingCachedScreenShotsViewController.progressBar.maxValue = remainingScreenShots;
            self.transmittingCachedScreenShotsViewController.progressBar.doubleValue = remainingScreenShots;
            self.latestNumberOfCachedScreenShotsWhileClosing = remainingScreenShots;
            if (message) {
                self.transmittingCachedScreenShotsViewController.message.stringValue = message;
            }
            if (operation) {
                self.transmittingCachedScreenShotsViewController.operations.stringValue = operation;
            }

            [transmittingCachedScreenShotsWindow setLevel:NSScreenSaverWindowLevel+1];
            transmittingCachedScreenShotsWindow.styleMask  &= ~(NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable);
            transmittingCachedScreenShotsWindow.title = NSLocalizedString(@"Finalizing Screen Proctoring", @"");
            NSWindowController *windowController = [[NSWindowController alloc] initWithWindow:transmittingCachedScreenShotsWindow];
            self.transmittingCachedScreenShotsWindowController = windowController;
            [self.transmittingCachedScreenShotsWindowController showWindow:nil];
        }
    });
}


- (void)updateTransmittingCachedScreenShotsWindowWithRemainingScreenShots:(NSInteger)remainingScreenShots message:(NSString * _Nullable)message operation:(NSString * _Nullable)operation totalScreenShots:(NSInteger)totalScreenShots
{
    [self updateTransmittingCachedScreenShotsWindowWithRemainingScreenShots:remainingScreenShots message:message operation:operation append:NO totalScreenShots:totalScreenShots];
}

- (void)updateTransmittingCachedScreenShotsWindowWithRemainingScreenShots:(NSInteger)remainingScreenShots message:(NSString * _Nullable)message operation:(NSString * _Nullable)operation append:(BOOL)append totalScreenShots:(NSInteger)totalScreenShots
{
    self.latestNumberOfCachedScreenShotsWhileClosing = remainingScreenShots;
    run_on_ui_thread(^{
        if (self->_transmittingCachedScreenShotsViewController) {
            self.transmittingCachedScreenShotsViewController.progressBar.doubleValue = remainingScreenShots;
            self.transmittingCachedScreenShotsViewController.progressBar.maxValue = totalScreenShots;
            if (message) {
                self.transmittingCachedScreenShotsViewController.message.stringValue = message;
            }
            if (operation) {
                NSString *updatedOperations = operation;
                if (append && self.operationsString.length > 0) {
                    NSString *separator = [self.operationsString hasSuffix:@"."] ? @"" : @".";
                    updatedOperations = [NSString stringWithFormat:@"%@%@ %@", self.operationsString, separator, operation];
                }
                self.transmittingCachedScreenShotsViewController.operations.stringValue = updatedOperations;
                self.operationsString = updatedOperations;
            }
        }
    });
}


- (void)allowQuit:(BOOL)allowQuit
{
    run_on_ui_thread(^{
        if (self->_transmittingCachedScreenShotsViewController) {
            self.transmittingCachedScreenShotsViewController.quitButton.hidden = !allowQuit;
        }
    });
}

- (void)closeTransmittingCachedScreenShotsWindow:(void (^ _Nonnull)(void))completion
{
    run_on_ui_thread(^{
        self.transmittingCachedScreenShotsViewController.uiDelegate = nil;
        [self.transmittingCachedScreenShotsWindowController close];
        self.transmittingCachedScreenShotsViewController = nil;
        [self closeLockModalWindows];
        completion();
    });
}


#pragma mark - Initialization depending on client or opened settings

- (void) conditionallyInitSEBWithCallback:(id)callback
                                 selector:(SEL)selector;
{
    if (_openingSettings) {
        DDLogDebug(@"OpeningSettings = true, abort %s", __FUNCTION__);
        return;
    }
    DDLogDebug(@"%s", __FUNCTION__);

    // If the user holds the Option key at startup to open the Settings window (and opening it is
    // allowed), open Settings instead of starting the session. The Option key is normally handled
    // in -didFinishLaunchingWithSettings, but when SEB reconfigures with deployed client settings
    // (a SEBClientSettings.seb in /Library/Preferences/) at launch, that method is skipped (see
    // -applicationDidFinishLaunchingProceed, guarded by _isReconfiguringToMDMConfig) and startup is
    // driven through -requestedRestart → this method, so the Option key would otherwise be ignored.
    // Only at initial startup (_startingUp), never on a mid-session restart.
    if (_startingUp && [self alternateKeyCheck]) {
        DDLogInfo(@"%s: Option key held at startup - opening the Settings window instead of starting the session.", __FUNCTION__);
        _alternateKeyPressed = YES;
        if (self.aboutWindow.isVisible) {
            [self closeAboutWindow];
        }
        [self saveCurrentPasteboardString];
        [self openPreferences:self];
        return;
    }

    /// Kiosk mode checks
    
    // Update AAC availability before version check
    [self updateAACAvailablility];

    // Check if running on minimal macOS version. If not allowed, abort initialization here: the
    // alert is presented (asynchronously under AAC on macOS 11) and SEB quits from its handler, so
    // the session must not continue to start.
    if (![self checkMinMacOSVersion]) {
        return;
    }

    // Check if the running SEB version is allowed by the current settings. If not,
    // abort initialization here: the alert is presented (deferred) and SEB quits,
    // so the session must not continue to start (no browser window etc.).
    if (![self checkAllowedSEBVersions]) {
        return;
    }

    // Check if AAC Assessment Mode is enforced but unsupported on this macOS version
    if (enforceAACUnsupportedMacOS) {
        BOOL aacDnsPrePinning = [[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_aacDnsPrePinning"];
        NSString *minRequiredVersion = aacDnsPrePinning ? @"macOS 11.2.5" : @"macOS 12.1";
        NSString *alertMessage = [NSString stringWithFormat:@"%@%@%@.",
                                  SEBShortAppName,
                                  NSLocalizedString(@" settings require AAC Assessment Mode, which is not supported on the macOS version installed on this device. Please update to at least ", @""),
                                  minRequiredVersion];
        DDLogError(@"%s %@", __FUNCTION__, alertMessage);

        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"AAC Assessment Mode Not Supported!", @"")];
        [modalAlert setInformativeText:alertMessage];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^terminateSEBAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            if (self.startingUp) {
                [self requestedExit:nil];
            } else {
                [self quitSEBOrSession];
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))terminateSEBAlertOK];
    }
    
    // Check if launched SEB is placed ("installed") in an Applications folder
    [self installedInApplicationsFolder];
    
    
    // Check if any prohibited processes are running and terminate them
    
    [[ProcessManager sharedProcessManager] updateMonitoredProcesses];
    
    // Log all running applications at session start for diagnostic purposes.
    // Only the first instance of each name/bundle-ID combination is logged to avoid
    // noise from multi-process apps (e.g. many Web Content processes).
    NSArray *runningAppsAtSessionStart = [NSWorkspace sharedWorkspace].runningApplications;
    DDLogInfo(@"Running applications at session start (%lu total):", (unsigned long)runningAppsAtSessionStart.count);
    NSMutableSet *loggedAppKeys = [NSMutableSet new];
    for (NSRunningApplication *app in runningAppsAtSessionStart) {
        NSString *name = app.localizedName ?: @"(unknown)";
        NSString *bundleID = app.bundleIdentifier ?: @"(no bundle ID)";
        NSString *key = [NSString stringWithFormat:@"%@|%@", name, bundleID];
        if (![loggedAppKeys containsObject:key]) {
            [loggedAppKeys addObject:key];
            DDLogDebug(@"  %@ (bundle ID: %@)", name, bundleID);
        }
    }
    
    if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_detectAccessibilityApps"] &&
        [self accessibilityAppDetectionSupported]) {
        [self addAccessibilityAppsToProhibitedApplicationsList];
    }
    
    NSArray *prohibitedApplications = [ProcessManager sharedProcessManager].prohibitedApplications;
    NSArray *prohibitedBSDProcesses = [ProcessManager sharedProcessManager].prohibitedBSDProcesses;
    
    [self terminateApplications:prohibitedApplications processes:prohibitedBSDProcesses starting:YES restarting:NO callback:callback selector:selector];
}


/// Queries the TCC database for apps with Accessibility permission and adds those that are
/// not explicitly permitted (via allowAccessibility on a permittedProcess entry) to the
/// prohibited applications list, so they are treated like any other prohibited app.
- (void) addAccessibilityAppsToProhibitedApplicationsList
{
    AccessibilityPermissionQueryResult *queryResult = [AccessibilityFeaturesManager accessibilityPermissionQuery];
    if (!queryResult.systemDatabaseAvailable) {
        // The system TCC database (the only place kTCCServiceAccessibility is recorded) could not
        // be read, so enumeration is INCOMPLETE. Do not treat this as "no prohibited apps": that
        // would silently satisfy the configured detection requirement. Log it as an error; the
        // Full Disk Access gate in -conditionallyInitSEBProcessesChecked… should normally prevent
        // reaching here without access.
        DDLogError(@"%s: The system TCC database could not be read; apps with Accessibility permission cannot be reliably detected. Detection is INCOMPLETE.", __FUNCTION__);
        return;
    }
    NSSet *accessibilityBundleIDs = queryResult.bundleIDs;
    NSSet *accessibilityExecutablePaths = queryResult.executablePaths;
    if (accessibilityBundleIDs.count == 0 && accessibilityExecutablePaths.count == 0) {
        DDLogDebug(@"%s: No apps or executables with Accessibility permission found", __FUNCTION__);
        return;
    }
    // Collect bundle IDs of permitted processes that are allowed to have Accessibility permission
    NSArray *permittedProcesses = [ProcessManager sharedProcessManager].permittedProcesses;
    NSMutableSet *allowedAccessibilityBundleIDs = [NSMutableSet new];
    for (NSDictionary *process in permittedProcesses) {
        if ([process[@"allowAccessibility"] boolValue] == YES) {
            NSString *bundleID = process[@"identifier"];
            if (bundleID.length > 0) {
                [allowedAccessibilityBundleIDs addObject:bundleID];
            }
        }
    }
    // Ensure apps with allowAccessibility = YES are not terminated at session start:
    // terminateApplications adds permittedApplications to its termination list, so remove
    // these apps from there. This applies regardless of AAC mode.
    NSMutableArray *permittedApplications = [ProcessManager sharedProcessManager].permittedApplications;
    for (NSString *bundleID in allowedAccessibilityBundleIDs) {
        [permittedApplications removeObject:bundleID];
    }
    // Add remaining accessibility apps (not explicitly permitted) to the prohibited list
    NSMutableArray *prohibitedApplications = [ProcessManager sharedProcessManager].prohibitedApplications;
    for (NSString *bundleID in accessibilityBundleIDs) {
        if (![allowedAccessibilityBundleIDs containsObject:bundleID] &&
            ![prohibitedApplications containsObject:bundleID]) {
            DDLogInfo(@"%s: App with Accessibility permission added to prohibited list: %@", __FUNCTION__, bundleID);
            [prohibitedApplications addObject:bundleID];
        }
    }

    // Path-based Accessibility grants (TCC client_type = 1): a process with no bundle identifier
    // that holds Accessibility permission, which could be misused to control the exam. These never
    // surface as prohibited *applications* (no bundle ID), so route them into
    // prohibitedExecutablePaths, matched by exact full path during termination. Path-based
    // permittedProcesses exemptions are planned for SEB 4.0 (the AEAssessmentBinaryExecutable AAC
    // API is macOS 27+); until then every path-attributed Accessibility grant is treated as
    // prohibited.
    NSMutableArray *prohibitedExecutablePaths = [ProcessManager sharedProcessManager].prohibitedExecutablePaths;
    for (NSString *rawExecutablePath in accessibilityExecutablePaths) {
        NSString *executablePath = rawExecutablePath.stringByStandardizingPath;
        if (executablePath.length > 0 &&
            ![prohibitedExecutablePaths containsObject:executablePath]) {
            DDLogInfo(@"%s: Executable with Accessibility permission (path client) added to prohibited executable paths: %@", __FUNCTION__, executablePath);
            [prohibitedExecutablePaths addObject:executablePath];
        }
    }
    if (accessibilityExecutablePaths.count > 0) {
        DDLogWarn(@"%s: Detected %lu non-bundle-ID executable(s) with Accessibility permission attributed by path (TCC client_type = 1); these will be terminated during the exam session.", __FUNCTION__, (unsigned long)accessibilityExecutablePaths.count);
    }
}


/// Force-terminates all currently running apps and executables that have Accessibility permission
/// and appear in the prohibited lists (i.e., not covered by allowAccessibility). Called after Full
/// Disk Access is granted, to catch any missed during the initial terminateApplications pass.
- (void) terminateRunningAccessibilityProhibitedApps
{
    AccessibilityPermissionQueryResult *queryResult = [AccessibilityFeaturesManager accessibilityPermissionQuery];
    if (!queryResult.systemDatabaseAvailable) {
        DDLogError(@"%s: The system TCC database could not be read; running apps with Accessibility permission cannot be reliably detected. Detection is INCOMPLETE.", __FUNCTION__);
        return;
    }
    NSSet *accessibilityBundleIDs = queryResult.bundleIDs;
    if (accessibilityBundleIDs.count == 0 && queryResult.executablePaths.count == 0) {
        return;
    }
    NSArray *prohibitedApplications = [ProcessManager sharedProcessManager].prohibitedApplications;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bundleID = app.bundleIdentifier;
        if (bundleID &&
            [accessibilityBundleIDs containsObject:bundleID] &&
            [prohibitedApplications containsObject:bundleID]) {
            DDLogInfo(@"%s: Force terminating running app with Accessibility permission: %@ (%@)",
                      __FUNCTION__, app.localizedName ?: bundleID, bundleID);
            [self killApplication:app];
        }
    }
    // Path clients (client_type = 1, non-bundle-ID executables) are not NSRunningApplications, so
    // scan the BSD process list and force-terminate any whose full path is prohibited.
    NSArray *prohibitedExecutablePaths = [ProcessManager sharedProcessManager].prohibitedExecutablePaths;
    if (prohibitedExecutablePaths.count != 0) {
        for (NSDictionary *process in [self getProcessArray]) {
            pid_t processPID = [process[@"PID"] intValue];
            NSString *runningExecutablePath = [ProcessManager getExecutablePathForPID:processPID].stringByStandardizingPath;
            if (runningExecutablePath.length > 0 &&
                [prohibitedExecutablePaths containsObject:runningExecutablePath]) {
                DDLogInfo(@"%s: Force terminating running executable with Accessibility permission: %@ (PID %d)",
                          __FUNCTION__, runningExecutablePath, processPID);
                [self killProcessWithPID:processPID];
            }
        }
    }
}


- (void) terminateApplications:(NSArray *)prohibitedApplications
                     processes:(NSArray *)prohibitedBSDProcesses
                      starting:(BOOL)starting
                    restarting:(BOOL)restarting
                      callback:(id)callback
                      selector:(SEL)selector
{
    DDLogDebug(@"%s starting: %d restarting: %d callback: %@ selector: %@", __FUNCTION__, starting, restarting, callback, NSStringFromSelector(selector));
   // Get all running processes, including daemons
    NSArray *allRunningProcesses = [self getProcessArray];
    self.runningProcesses = allRunningProcesses;
    
    NSMutableArray <NSRunningApplication *>*runningApplications = [NSMutableArray new];
    NSMutableArray <NSDictionary *>*runningProcesses = [NSMutableArray new];
    
    NSArray *permittedApplications = [ProcessManager sharedProcessManager].permittedApplications;
    if (permittedApplications && permittedApplications.count > 0) {
        DDLogInfo(@"There are permitted additional applications (which will be added to the list of apps to be quit before %@ the exam session): %@", starting ? @"starting" : @"ending", permittedApplications);
        prohibitedApplications = [prohibitedApplications arrayByAddingObjectsFromArray:permittedApplications];
    }
    BOOL autoQuitApplications = [[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_autoQuitApplications"];
    
    // Check if any prohibited processes are running
    for (NSDictionary *process in allRunningProcesses) {
        NSNumber *PID = process[@"PID"];
        pid_t processPID = PID.intValue;
        NSRunningApplication *runningApplication = [NSRunningApplication runningApplicationWithProcessIdentifier:processPID];
        NSString *bundleID = runningApplication.bundleIdentifier;
        if (bundleID) {
            // NSRunningApplication
            NSPredicate *processFilter = [NSPredicate predicateWithFormat:@"%@ LIKE self", bundleID];
            NSArray *matchingProhibitedApplications = [prohibitedApplications filteredArrayUsingPredicate:processFilter];
            if (matchingProhibitedApplications.count != 0) {
                DDLogInfo(@"This %@ application is running and has to be quit first before %@ the exam session: %@", starting ? @"not allowed" : @"permitted", starting ? @"starting" : @"ending", matchingProhibitedApplications);
                NSURL *appURL = [self getBundleOrExecutableURL:runningApplication];
                if (appURL && starting) {
                    // Add the app's file URL, so we can restart it when exiting SEB
                    [_terminatedProcessesExecutableURLs addObject:appURL];
                }
                NSDictionary *prohibitedProcess = [[ProcessManager sharedProcessManager] prohibitedProcessWithIdentifier:bundleID];
                if ([prohibitedProcess[@"strongKill"] boolValue] == YES) {
                    DDLogInfo(@"Settings allow to force terminate this running application: %@", runningApplication);
                    if (![runningApplication kill]) {
                        [runningApplications addObject:runningApplication];
                    }
                } else {
                    [runningApplications addObject:runningApplication];
                    if (autoQuitApplications) {
                        [runningApplication terminate];
                    }
                }
            }
        } else {
            // BSD process
            NSPredicate *processNameFilter = [NSPredicate predicateWithFormat:@"%@ LIKE self", process[@"name"]];
            NSArray *filteredProcesses = [prohibitedBSDProcesses filteredArrayUsingPredicate:processNameFilter];
            if (filteredProcesses.count != 0) {
                NSDictionary *prohibitedProcess = [[ProcessManager sharedProcessManager] prohibitedProcessWithExecutable:process[@"name"]];
                DDLogInfo(@"This not allowed process is running and has to terminated before %@ the exam session: %@", starting ? @"starting" : @"ending", prohibitedProcess);
                if ([prohibitedProcess[@"strongKill"] boolValue] == YES) {
                    if (![NSRunningApplication killProcessWithPID:processPID error:nil]) {
                        [runningProcesses addObject:process];
                    } else {
                        NSString *executablePath = [ProcessManager getExecutablePathForPID:processPID];
                        if (executablePath) {
                            NSURL *processURL = [NSURL fileURLWithPath:executablePath isDirectory:NO];
                            // Add the process' file URL, so we can restart it when exiting SEB
                            [_terminatedProcessesExecutableURLs addObject:processURL];
                        }
                    }
                } else {
                    [runningProcesses addObject:process];
                }
            } else {
                // Full-path match for path-attributed prohibited executables (non-bundle-ID
                // processes that hold Accessibility permission). prohibitedExecutablePaths is
                // normally empty, so a path is resolved only when there is something to match.
                NSArray *prohibitedExecutablePaths = [ProcessManager sharedProcessManager].prohibitedExecutablePaths;
                if (prohibitedExecutablePaths.count != 0) {
                    NSString *runningExecutablePath = [ProcessManager getExecutablePathForPID:processPID].stringByStandardizingPath;
                    if (runningExecutablePath.length > 0 &&
                        [prohibitedExecutablePaths containsObject:runningExecutablePath]) {
                        DDLogInfo(@"This not allowed executable (matched by path) is running and has to be terminated before %@ the exam session: %@", starting ? @"starting" : @"ending", runningExecutablePath);
                        if (![NSRunningApplication killProcessWithPID:processPID error:nil]) {
                            [runningProcesses addObject:process];
                        } else if (starting) {
                            // Add the executable's file URL, so we can restart it when exiting SEB
                            [_terminatedProcessesExecutableURLs addObject:[NSURL fileURLWithPath:runningExecutablePath isDirectory:NO]];
                        }
                    }
                }
            }
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // Check if all prohibited processes did terminate and otherwise prompt the user
        if (runningApplications.count + runningProcesses.count > 0) {
            self.processListViewController.runningApplications = runningApplications;
            self.processListViewController.runningProcesses = runningProcesses;
            self.processListViewController.callback = callback;
            self.processListViewController.selector = selector;
            self.processListViewController.starting = starting;
            self.processListViewController.restarting = restarting;
            
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
            
            NSWindow *runningProcessesListWindow;
            runningProcessesListWindow = [NSWindow windowWithContentViewController:self.processListViewController];
            [runningProcessesListWindow setLevel:NSMainMenuWindowLevel+5];
            runningProcessesListWindow.title = NSLocalizedString(@"Prohibited Processes Are Running", @"");
            NSWindowController *processListWindowController = [[NSWindowController alloc] initWithWindow:runningProcessesListWindow];
            self.runningProcessesListWindowController = processListWindowController;
            // Check if the process wasn't closed in the meantime (race condition)
            // important: processListViewController must be accessed with the instance variable
            // _processListViewController here and not using the property self.processListViewController
            // as otherwise a new instance of the controller will be allocated
            if (self->_processListViewController &&
                self->_processListViewController.runningApplications.count +
                self->_processListViewController.runningProcesses.count > 0) {
                runningProcessesListWindow.delegate = self.processListViewController;
                [self.runningProcessesListWindowController showWindow:nil];
                return;
            }
        } else {
            [self conditionallyContinueAfterTerminatingAppsWithCallback:callback restarting:restarting selector:selector starting:starting];
        }
    });
}


- (void) conditionallyContinueAfterTerminatingAppsWithCallback:(id)callback restarting:(BOOL)restarting selector:(SEL)selector starting:(BOOL)starting
{
    DDLogDebug(@"%s callback: %@ restarting: %d selector: %@ starting: %d", __FUNCTION__, callback, restarting, NSStringFromSelector(selector), starting);
    if (starting) {
        [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
    } else {
        if (callback == nil) {
            [self sessionQuitRestartContinue:restarting];
        } else {
            DDLogDebug(@"%s, continue with callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
            IMP imp = [callback methodForSelector:selector];
            void (*func)(id, SEL) = (void *)imp;
            func(callback, selector);
        }
    }
}


- (NSMutableArray *)checkProcessesRunning:(NSMutableArray *)runningProcesses
{
    // Get all running processes, including daemons
    NSArray *allRunningProcesses = [self getProcessArray];
    self.runningProcesses = allRunningProcesses;
    
    NSUInteger i=0;
    while (i < (runningProcesses).count) {
        NSDictionary *runningProcess = (runningProcesses)[i];
        if (![allRunningProcesses containsObject:runningProcess]) {
            DDLogDebug(@"Running process %@ did terminate", runningProcess[@"name"]);
            [runningProcesses removeObjectAtIndex:i];
        } else {
            i++;
        }
    }
    return runningProcesses;
}


// Returns YES if the current session requires a permission that can ONLY be granted in System
// Settings and is not currently granted — which means an active AAC assessment session must be
// ended first so the prompt / System Settings is reachable (the student can't open System
// Settings while AAC is active). Pure status queries — never shows UI.
//
// Camera and microphone are counted ONLY when previously Denied/Restricted: a NotDetermined
// status shows an in-context system prompt that works while AAC is active, so it doesn't
// require ending AAC. FDA, Screen Recording and Accessibility have no usable in-context grant,
// so any missing state counts. (Location is handled separately, in -conditionallyStartAAC…,
// where it is requested while AAC is off just before the assessment session begins.)
// Whether SEB can detect other apps' Accessibility permission on this macOS version.
// Detection reads the *system* TCC database (/Library/Application Support/com.apple.TCC/TCC.db),
// which requires Full Disk Access. On macOS 11 the OS denies read access to that database even
// when Full Disk Access has been granted (open()/stat() fail with EACCES / "Permission denied"),
// so the feature cannot work and its FDA dialog would be an unsatisfiable loop. FDA to the system
// TCC database is only reliably granted to apps on macOS 12 and later.
- (BOOL) accessibilityAppDetectionSupported
{
    if (@available(macOS 12.0, *)) {
        return YES;
    }
    return NO;
}

- (BOOL) permissionAuthorizationRequiresEndingAAC
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];

    // Full Disk Access (only grantable in System Settings; only usable on macOS 12+)
    if ([self accessibilityAppDetectionSupported] &&
        [preferences secureBoolForKey:@"org_safeexambrowser_SEB_detectAccessibilityApps"] &&
        !AccessibilityFeaturesManager.hasFullDiskAccess) {
        return YES;
    }

    BOOL browserMediaCaptureScreen = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureScreen"];
    BOOL screenProctoringEnable = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"];

    // Screen Recording (only grantable in System Settings)
    if (browserMediaCaptureScreen || screenProctoringEnable) {
        if (@available(macOS 11.0, *)) {
            if (!CGPreflightScreenCaptureAccess()) {
                return YES;
            }
        }
    }

    // Accessibility, required for screen proctoring (only grantable in System Settings)
    if (screenProctoringEnable) {
        NSDictionary *options = @{(__bridge id)kAXTrustedCheckOptionPrompt : @NO};
        if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
            return YES;
        }
    }

    // Camera / microphone: only a Denied/Restricted status needs System Settings; NotDetermined
    // shows an in-context system prompt that works under AAC.
    BOOL cameraNeeded = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureCamera"] ||
                        [preferences secureBoolForKey:@"org_safeexambrowser_SEB_jitsiMeetEnable"] ||
                        [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomEnable"];
    BOOL microphoneNeeded = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureMicrophone"] ||
                            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_jitsiMeetEnable"] ||
                            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomEnable"];
    // -authorizationStatusForMediaType: (and the TCC camera/microphone permissions) exist only
    // on macOS 10.14+; on older systems there is nothing to end AAC for here.
    if (@available(macOS 10.14, *)) {
        if (cameraNeeded) {
            AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
                return YES;
            }
        }
        if (microphoneNeeded) {
            AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
            if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
                return YES;
            }
        }
    }

    return NO;
}

- (void) conditionallyInitSEBProcessesCheckedWithCallback:(id)callback
                                                 selector:(SEL)selector
{
    if (_openingSettings) {
        DDLogDebug(@"OpeningSettings = true, abort %s", __FUNCTION__);
        return;
    }
    DDLogDebug(@"%s", __FUNCTION__);

    // If reconfiguring from an active AAC session and a permission that can only be granted in
    // System Settings is missing, end AAC now so its prompt / System Settings is reachable. The
    // whole permission phase (this method + the media/screen/accessibility checks) then runs with
    // AAC off; a new AAC session is (re)started afterwards (see -assessmentSessionDidEndWithCallback:,
    // _checkingPermissionsAfterAACEnd, which resumes this method). On initial start AAC is not yet
    // active, so this is a no-op there.
    if (self.assessmentModeManager && self.assessmentModeManager.assessmentSession.active &&
        [self permissionAuthorizationRequiresEndingAAC]) {
        DDLogInfo(@"A System-Settings-only permission is missing; ending AAC temporarily so it can be granted.");
        _checkingPermissionsAfterAACEnd = YES;
        [self.assessmentModeManager endAssessmentModeWithCallback:callback selector:selector quittingToAssessmentMode:NO];
        return;
    }

    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if (![preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowVirtualMachine"]) {
        // Check if SEB is running inside a virtual machine
        SInt32        myAttrs;
        OSErr        myErr = noErr;
        
        // Get details for the present operating environment
        // by calling Gestalt (Userland equivalent to CPUID)
        myErr = Gestalt(gestaltX86AdditionalFeatures, &myAttrs);
        if ((myErr == noErr && ((myAttrs & (1UL << 31)) | (myAttrs == 0x209))) || [self.systemManager.systemInfo.sysModelID localizedCaseInsensitiveContainsString:[[NSString alloc] initWithData:[[NSData alloc] initWithBase64EncodedString:@"dklyVFVhTA==" options:NSDataBase64DecodingIgnoreUnknownCharacters] encoding:NSUTF8StringEncoding]] || [self.systemManager.systemInfo.sysModelID localizedCaseInsensitiveContainsString:[[NSString alloc] initWithData:[[NSData alloc] initWithBase64EncodedString:@"dk1XYVJF" options:NSDataBase64DecodingIgnoreUnknownCharacters] encoding:NSUTF8StringEncoding]] || [self.systemManager.systemInfo.sysModelID localizedCaseInsensitiveContainsString:[[NSString alloc] initWithData:[[NSData alloc] initWithBase64EncodedString:@"cUVtVQ==" options:NSDataBase64DecodingIgnoreUnknownCharacters] encoding:NSUTF8StringEncoding]] || [self.systemManager.systemInfo.sysModelID localizedCaseInsensitiveContainsString:[[NSString alloc] initWithData:[[NSData alloc] initWithBase64EncodedString:@"UEFyQWxsRWxT" options:NSDataBase64DecodingIgnoreUnknownCharacters] encoding:NSUTF8StringEncoding]]) {
            // Bit 31 is set: VMware Hypervisor running (?)
            // or gestaltX86AdditionalFeatures values of VirtualBox detected
            DDLogError(@"SERIOUS SECURITY ISSUE DETECTED: SEB was started up in a virtual machine! gestaltX86AdditionalFeatures = %X", myAttrs);
            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:NSLocalizedString(@"Virtual Machine Detected!", @"")];
            [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"You are not allowed to run %@ inside a virtual machine!", @""), SEBShortAppName]];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
            [modalAlert setAlertStyle:NSAlertStyleCritical];
            void (^vmDetectedHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
                [self quitSEBOrSession];
            };
            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))vmDetectedHandler];
            return;
        } else {
            DDLogInfo(@"SEB is running on a native system (no VM) gestaltX86AdditionalFeatures = %X", myAttrs);
        }
        
        bool    virtualMachine = false;
        // STR or SIDT code?
        virtualMachine = insideMatrix();
        if (virtualMachine) {
            DDLogError(@"SERIOUS SECURITY ISSUE DETECTED: SEB was started up in a virtual machine (Test2)!");
        }
    }
    
    // Check for Full Disk Access if accessibility app detection is enabled, BEFORE the
    // download/log folder access checks below: FDA is required to query the TCC database for
    // apps with Accessibility permission, and granting it also grants access to those folders,
    // so the separate folder-access prompts are then no longer needed.
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_detectAccessibilityApps"] &&
        ![self accessibilityAppDetectionSupported]) {
        DDLogWarn(@"%s: detectAccessibilityApps is enabled but accessibility-app detection is unavailable on this macOS version (Full Disk Access to the system TCC database is not supported before macOS 12). Skipping the Full Disk Access requirement and detection.", __FUNCTION__);
    } else if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_detectAccessibilityApps"]) {
        FullDiskAccessProbeResult *fdaProbe = AccessibilityFeaturesManager.fullDiskAccessProbe;
        if (fdaProbe.status != FullDiskAccessStatusGranted) {
            // Distinguish "the grant is present but still not working" from a first-time missing
            // grant: after the user has already visited System Settings and retried at least once
            // and access still fails, repeating "Full Disk Access is not granted" is misleading
            // (it usually is granted, just not applied to this copy of SEB). Escalate to a dialog
            // that reports the actual database-access error and offers actionable guidance.
            BOOL escalate = self.fullDiskAccessRetryCount >= 1;
            long errnoCode = (long)fdaProbe.errnoCode;
            NSString *errnoDesc = fdaProbe.errnoDescription;
            // EACCES (Permission denied) is a POSIX/filesystem denial: the TCC folder's
            // permissions/ownership have been changed from their macOS default, so even a
            // granted Full Disk Access can't help. Any other error (typically EPERM,
            // "Operation not permitted") is a TCC denial: POSIX allows access but Full Disk
            // Access isn't granted, or the grant doesn't apply to this copy of SEB. The two
            // cases need different guidance.
            BOOL posixDenied = (fdaProbe.errnoCode == EACCES);
            DDLogError(@"%s: Full Disk Access not effective (status %ld, %@ failed with errno %ld: %@). Attempt %ld, escalate=%d.",
                       __FUNCTION__, (long)fdaProbe.status, fdaProbe.failedOperation, errnoCode, errnoDesc,
                       (long)self.fullDiskAccessRetryCount, escalate);
            // Present the alert asynchronously on the main queue: this method can be reached
            // synchronously while still inside a Core Animation transaction commit from
            // window/screen setup, and -[NSAlert runModal] is suppressed inside a transaction.
            // Deferring lets the transaction commit first.
            dispatch_async(dispatch_get_main_queue(), ^{
                [AccessibilityFeaturesManager openFullDiskAccessSettings];
                [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
                NSAlert *modalAlert = [self newAlert];
                if (escalate && posixDenied) {
                    // EACCES: the file system itself denied access — folder permissions changed.
                    [modalAlert setMessageText:NSLocalizedString(@"Full Disk Access Not Working", @"")];
                    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"%@ cannot read the macOS system database that lists apps with Accessibility permissions because the file system denied access (error %ld: %@ at /Library/Application Support/com.apple.TCC). The permissions of that system folder appear to have been changed from their macOS default (drwxr-xr-x, owner root, group wheel). An administrator should restore the default permissions (for example with “sudo chown root:wheel” and “sudo chmod 755” on that folder), then click Retry.", @""), SEBShortAppName, errnoCode, errnoDesc]];
                } else if (escalate) {
                    // EPERM or other: POSIX allows access but TCC denied it — Full Disk Access
                    // isn't granted, or the grant doesn't apply to this copy of SEB.
                    [modalAlert setMessageText:NSLocalizedString(@"Full Disk Access Not Working", @"")];
                    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Full Disk Access still isn't in effect for %@, so it cannot read the macOS system database that lists apps with Accessibility permissions (error %ld: %@ at /Library/Application Support/com.apple.TCC). Make sure Full Disk Access is enabled for %@ in System Settings / Privacy & Security / Full Disk Access. If it is already enabled, the grant may not apply to this copy of %@ (for example if it was updated in place or launched from a quarantined location) — remove %@ from the list, reinstall it by dragging it into the Applications folder, and add it again. Then click Retry.", @""), SEBShortAppName, errnoCode, errnoDesc, SEBShortAppName, SEBShortAppName, SEBShortAppName]];
                } else {
                    [modalAlert setMessageText:NSLocalizedString(@"Grant Full Disk Access", @"")];
                    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"To detect apps with Accessibility permissions, %@ requires Full Disk Access. %@ is not reading any other data than the macOS system list of applications with Accessibility permissions. Please enable it in System Settings / Privacy & Security / Full Disk Access, then click Retry.", @""), SEBShortAppName, SEBShortAppName]];
                }
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
                [modalAlert setAlertStyle:NSAlertStyleWarning];
                // Downgrade the classic kiosk mode so System Settings / Full Disk Access can be shown
                // in the foreground while this dialog waits for the permission. Called here, after the
                // alert window exists (added to _modalAlertWindows in -newAlert), so the alert is also
                // lowered below/around System Settings. Restored on the success and Quit paths below.
                [self relaxKioskModeForPermissionDialog];
                void (^fullDiskAccessHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch (answer) {
                        case NSAlertFirstButtonReturn:
                            // Count this retry so the next unsuccessful pass escalates to the
                            // accurate database-access error instead of looping the same message.
                            self.fullDiskAccessRetryCount++;
                            [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
                            return;
                        case NSAlertSecondButtonReturn:
                            [self restoreKioskModeAfterPermissionDialog];
                            [[NSNotificationCenter defaultCenter] postNotificationName:@"requestQuitSEBOrSession" object:self];
                            return;
                        default:
                            DDLogError(@"Alert for Full Disk Access was dismissed by the system with NSModalResponse %ld. Retrying", (long)answer);
                            self.fullDiskAccessRetryCount++;
                            [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
                            return;
                    }
                };
                // Bring System Settings (opened above) to the foreground shortly after the alert is
                // shown. -runModalAlert: below blocks the main thread in -[NSAlert runModal] (which
                // activates SEB and doesn't drain the main queue), so schedule this on a background
                // queue and call -[NSRunningApplication activateWithOptions:] (thread-safe) directly.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                               dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    [self raiseSystemSettingsToForeground];
                });
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))fullDiskAccessHandler];
            });
            return;
        }
        // Full Disk Access is available (possibly just granted via the dialog above): restore the
        // strict kiosk mode if it was downgraded for that dialog before continuing.
        self.fullDiskAccessRetryCount = 0;
        [self restoreKioskModeAfterPermissionDialog];
        // Full Disk Access is available: update the prohibited list and terminate any
        // accessibility apps that are still running (may have been missed before FDA was granted).
        [self addAccessibilityAppsToProhibitedApplicationsList];
        [self terminateRunningAccessibilityProhibitedApps];
    }

    // Note: Removed privacy permission check for the configured log directory.
    // -initializeLogger (via -resolvedConfiguredLogDirectoryPath) follows symbolic links/aliases
    // of the configured directory and falls back to the default log directory if it isn't
    // accessible, so a redirected or protected log directory can't block starting SEB (issue #654).

    // Check for access control privacy permissions to access download folders
    
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDownUploads"] && [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDownloads"]) {
        NSURL *downloadDirectory = [self.browserController downloadDirectoryURL];
        BOOL isAccessible = [self directoryIsAccessible:downloadDirectory directoryType:@"download"];
        if (isAccessible) {
            DDLogInfo(@"Configured download directory %@", downloadDirectory.path);
            [self conditionallyInitSEBPermissionsCheckWithCallback:callback selector:selector];
        } else {
            DDLogError(@"Can not access configured download directory %@, ask user to grant privacy access permission.", downloadDirectory.path);
            [[NSWorkspace sharedWorkspace] openURL: [NSURL URLWithString:pathToSecurityPrivacyPreferences]];
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];

            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:NSLocalizedString(@"Grant access to Folder", @"")];
            [modalAlert setInformativeText:[NSString stringWithFormat:@"%@ %@", [NSString stringWithFormat:NSLocalizedString(@"Current settings require access to the directory %@ for saving downloads.", @""), downloadDirectory.path], self.privacyFilesFoldersMessageString]];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
            [modalAlert setAlertStyle:NSAlertStyleWarning];
            void (^privacyGrantAccessFilesFolderHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
                switch(answer)
                {
                    case NSAlertFirstButtonReturn:
                    {
                        [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
                        return;
                    }
                        
                    case NSAlertSecondButtonReturn:
                    {
                        [[NSNotificationCenter defaultCenter]
                         postNotificationName:@"requestQuitSEBOrSession" object:self];
                        return;
                    }
                        
                    default:
                        // Can get invoked in case of NSModalResponseStop=-1000 or NSModalResponseAbort=-1001
                    {
                        DDLogError(@"Alert for granting access to download folder was dismissed by the system with NSModalResponse %ld. Retrying", (long)answer);
                        [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
                        return;
                    }
                }
            };
            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))privacyGrantAccessFilesFolderHandler];
            return;
        }
    } else {
        [self conditionallyInitSEBPermissionsCheckWithCallback:callback selector:selector];
    }
}

- (BOOL) directoryIsAccessible:(NSURL *)directoryURL directoryType:(NSString *)directoryType
{
    BOOL isAccessible = NO;
    if (directoryURL) {
        NSFileManager *fileManager= [NSFileManager defaultManager];
        NSError *error;
        NSArray<NSURL *> *downloadDirectoryContents = [fileManager contentsOfDirectoryAtURL:directoryURL includingPropertiesForKeys:nil options:0 error:&error];
        DDLogInfo(@"%@ directory can %@be accessed%@.", [directoryType capitalizedString], downloadDirectoryContents ? @"" : @"not ", error ? [NSString stringWithFormat:@" with error: %@", error] : @"");
        if (error == nil) {
            isAccessible = YES;
        } else {
            DDLogError(@"Accessing %@ directory at %@ failed with error %@.%@", directoryType, directoryURL, error, error.code == 257 ? @" Likely the Privacy access control permissions for this folder are not yet granted or were denied (see System Settings / Privacy & Security / Files & Folders / Safe Exam Browser." : @"");
        }
    }
    return isAccessible;
}




- (void) conditionallyInitSEBPermissionsCheckWithCallback:(id)callback
                                                selector:(SEL)selector
{
    DDLogDebug(@"%s", __FUNCTION__);
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    
    // Check microphone/camera/screen capturing/proctoring permissions
    
    BOOL browserMediaCaptureCamera = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureCamera"];
    BOOL browserMediaCaptureMicrophone = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureMicrophone"];
    BOOL browserMediaCaptureScreen = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureScreen"];
    
    BOOL screenProctoringEnable = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"];
    BOOL jitsiMeetEnable = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_jitsiMeetEnable"];
    BOOL zoomEnable = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomEnable"];
    BOOL proctoringSession = jitsiMeetEnable || zoomEnable;
    BOOL webApplications = browserMediaCaptureCamera || browserMediaCaptureMicrophone;
    if (jitsiMeetEnable || zoomEnable) {
        browserMediaCaptureCamera = YES;
        browserMediaCaptureMicrophone = YES;
    }
    BOOL isETHExam = [self.sessionState.startURL.host hasSuffix:@"ethz.ch"] ||
    [_serverController.url.host hasSuffix:@"ethz.ch"];
    
    if ((zoomEnable && !ZoomProctoringSupported) || (jitsiMeetEnable && !JitsiMeetProctoringSupported)) {
        NSString *notAvailableRequiredRemoteProctoringService = [NSString stringWithFormat:@"%@%@", zoomEnable && !ZoomProctoringSupported ? @"Zoom " : @"",
                                                                 jitsiMeetEnable && !JitsiMeetProctoringSupported ? @"Jitsi Meet " : @""];
        DDLogError(@"%@Remote proctoring not available", notAvailableRequiredRemoteProctoringService);
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"Remote Proctoring Not Available", @"")];
        [modalAlert setInformativeText:[NSString stringWithFormat:@"%@%@", [NSString stringWithFormat:NSLocalizedString(@"Current settings require %@remote proctoring, which this %@ version doesn't support. Use the correct %@ version required by your exam organizer.", @""), notAvailableRequiredRemoteProctoringService, SEBShortAppName, SEBShortAppName], zoomEnable == NO ? @"" : [NSString stringWithFormat:@"\n\n%@", NSLocalizedString(@"Due to Zoom licensing issues, Zoom live proctoring is only available for SEB Alliance members. Please see https://safeexambrowser.org/alliance.", @"")]]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleWarning];
        void (^remoteProctoringDisclaimerHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"requestQuitSEBOrSession" object:self];
            return;
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))remoteProctoringDisclaimerHandler];
        return;
    }
    
    // Note: the Full Disk Access check (gated by detectAccessibilityApps) runs earlier, in
    // -conditionallyInitSEBProcessesCheckedWithCallback:, BEFORE the download/log folder access
    // checks — granting FDA also grants access to those folders, avoiding extra folder prompts.

    if (browserMediaCaptureScreen || screenProctoringEnable) {
        if (@available(macOS 10.15.4, *)) {
            // AAC hides system permission dialogs behind its restricted UI, so end it first
            if (self.assessmentModeManager && self.assessmentModeManager.assessmentSession.active) {
                DDLogDebug(@"%s: AAC session is active, ending it temporarily so system permission dialogs are visible", __FUNCTION__);
                _checkingPermissionsAfterAACEnd = YES;
                [self.assessmentModeManager endAssessmentModeWithCallback:callback selector:selector quittingToAssessmentMode:NO];
                return;
            }
            NSString *accessibilityPermissionsTitleString = @"";
            NSString *accessibilityPermissionsMessageString = @"";
            if (screenProctoringEnable) {
                // Check if also Accessibility permissions need to be granted
                NSDictionary *options = @{(__bridge id)
                                          kAXTrustedCheckOptionPrompt : @NO};
                if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                    accessibilityPermissionsTitleString = accessibilityTitleString;
                    accessibilityPermissionsMessageString = [NSString stringWithFormat:@"\n\n%@", self.accessibilityMessageString];
                }
            }
            if (@available(macOS 11, *)) {
                if (!CGPreflightScreenCaptureAccess()) {
                    screenCapturePermissionsRequested = YES;
                    if (self.examSession && self.secureClientSession) {
                        // When running an exam session and the client session is secure (has quit pw set), we need to quit the exam session first
                        // but the user or an exam admin will have to quit SEB from the client session manually
                        NSAlert *modalAlert = [self newAlert];
                        [modalAlert setMessageText:[NSString stringWithFormat:@"%@%@", NSLocalizedString(@"Permissions Required for Screen Capture", @""), accessibilityPermissionsTitleString]];
                        [modalAlert setInformativeText:[NSString stringWithFormat:@"%@%@", [NSString stringWithFormat:NSLocalizedString(@"For this exam session, screen capturing is required. You need to authorize Screen Recording for %@ in System Settings / Security & Privacy%@. Then restart %@ and your exam.", @""), SEBFullAppNameClassic, [NSString stringWithFormat:NSLocalizedString(@" (after quitting %@)", @""), SEBShortAppName], SEBShortAppName], accessibilityPermissionsMessageString]];
                        [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit Session", @"")];
                        [modalAlert setAlertStyle:NSAlertStyleCritical];
                        void (^permissionsForProctoringHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                            [self removeAlertWindow:modalAlert.window];
                            [[NSNotificationCenter defaultCenter]
                             postNotificationName:@"requestQuitSEBOrSession" object:self];
                        };
                        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))permissionsForProctoringHandler];
                        return;
                    } else {
                        [[NSNotificationCenter defaultCenter]
                         postNotificationName:@"requestQuitSEBOrSession" object:self];
                        return;
                    }
                }
            }
        }
    }
    
    void (^conditionallyStartProctoring)(void);
    conditionallyStartProctoring =
    ^{
        // OK action handler
        void (^startRemoteProctoringOK)(void) =
        ^{
            if (screenProctoringEnable) {
                
            }
            if (zoomEnable) {
                [self openZoomView];
                [self.zoomController openZoomWithSender:self];
            }
            // Continue starting the exam session
            [self conditionallyStartAACWithCallback:callback selector:selector];
        };
        
        void (^conditionallyStartZoomProctoring)(void);
        conditionallyStartZoomProctoring =
        ^{
            if (zoomEnable) {
                // Check if previous SEB session already had proctoring active
                if (self.previousSessionZoomEnabled) {
                    run_on_ui_thread(startRemoteProctoringOK);
                } else {
                    NSAlert *modalAlert = [self newAlert];
                    [modalAlert setMessageText:NSLocalizedString(@"Remote Proctoring Session", @"")];
                    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"The current session will be remote proctored using a live video and audio stream, which is sent to an individually configured server. Ask your examinator about their privacy policy. %@ itself doesn't connect to any centralized %@ proctoring server, your exam provider decides which proctoring service/server to use.", @""), SEBShortAppName, SEBShortAppName]];
                    [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                    [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
                    [modalAlert setAlertStyle:NSAlertStyleWarning];
                    void (^remoteProctoringDisclaimerHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                        [self removeAlertWindow:modalAlert.window];
                        switch(answer)
                        {
                            case NSAlertFirstButtonReturn:
                            {
                                run_on_ui_thread(startRemoteProctoringOK);
                                return;
                            }
                                
                            case NSAlertSecondButtonReturn:
                            {
                                [[NSNotificationCenter defaultCenter]
                                 postNotificationName:@"requestQuitSEBOrSession" object:self];
                                return;
                            }
                                
                            default:
                                // Can get invoked in case of NSModalResponseStop=-1000 or NSModalResponseAbort=-1001
                            {
                                DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Canceling session with enabled remote proctoring.", (long)answer);
                                [self requestedRestart];
                                return;
                            }
                        }
                    };
                    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))remoteProctoringDisclaimerHandler];
                    return;
                }
            } else {
                // Continue starting the exam session
                startRemoteProctoringOK();
            }
        };
        
        void (^conditionallyStartScreenProctoring)(void);
        conditionallyStartScreenProctoring =
        ^{
            if (screenProctoringEnable) {
                NSDictionary *options = @{(__bridge id)
                                          kAXTrustedCheckOptionPrompt : @NO};
                NSAlert *modalAlert = nil;
                if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                    DDLogWarn(@"SEB is not trusted in Privacy / Accessibility, prompt the user to grant access in Settings");
                    modalAlert = [self newAlert];
                    [modalAlert setMessageText:NSLocalizedString(@"Accessibility Permissions Required", @"")];
                    [modalAlert setInformativeText:[NSString stringWithFormat:@"%@ %@", self.accessibilityMessageString, [NSString stringWithFormat:NSLocalizedString(@"Then restart %@/the exam.", @""), SEBShortAppName]]];
                    [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                    [modalAlert setAlertStyle:NSAlertStyleCritical];
                    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow
                      completionHandler:^(NSModalResponse returnCode) {
                        [self removeAlertWindow:modalAlert.window];
                        NSDictionary *options = @{(__bridge id)
                                                  kAXTrustedCheckOptionPrompt : @YES};
                        if (AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                            conditionallyStartZoomProctoring();
                        } else {
                            // Switch the kiosk mode off and override settings for menu bar: Show it while prefs are open
                            [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
                            [self switchKioskModeAppsAllowed:YES overrideShowMenuBar:YES];
                            // Close the black background covering windows
                            [self closeCapWindows];
                            
                            NSAlert *modalAlert = [self newAlert];
                            [modalAlert setMessageText:NSLocalizedString(@"Waiting for Accessibility Permissions", @"")];
                            [modalAlert setInformativeText:[NSString stringWithFormat:@"%@ %@", self.accessibilityMessageString, [NSString stringWithFormat:NSLocalizedString(@"Then restart %@/the exam.", @""), SEBShortAppName]]];
                            [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
                            [modalAlert setAlertStyle:NSAlertStyleCritical];
                            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow
                              completionHandler:^(NSModalResponse returnCode) {
                                [[NSNotificationCenter defaultCenter]
                                 postNotificationName:@"requestQuitSEBOrSession" object:self];
                            }];
                        }
                    }];
                    return;
                }
            }
            conditionallyStartZoomProctoring();
        };
        

        if (screenProctoringEnable) {
            // Check if previous SEB session already had proctoring active
            if (!self.previousSessionScreenProctoringEnabled) {
                NSAlert *modalAlert = [self newAlert];
                [modalAlert setMessageText:NSLocalizedString(@"Screen Proctoring Session", @"")];
                [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Your screen will be recorded during this exam in accordance with the specifications and data privacy regulations of your exam provider. If you have any questions, please contact your exam provider.%@", @""), isETHExam ? @"":[NSString stringWithFormat:NSLocalizedString(@" %@ itself doesn't connect to any centralized %@ screen proctoring server, your exam provider decides which proctoring service/server to use.", @""), SEBShortAppName, SEBShortAppName]]];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
                [modalAlert setAlertStyle:NSAlertStyleWarning];
                void (^remoteProctoringDisclaimerHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch(answer)
                    {
                        case NSAlertFirstButtonReturn:
                        {
                            self.previousSessionScreenProctoringEnabled = YES;
                            run_on_ui_thread(conditionallyStartScreenProctoring);
                            return;
                        }
                            
                        case NSAlertSecondButtonReturn:
                        {
                            [[NSNotificationCenter defaultCenter]
                             postNotificationName:@"requestQuitSEBOrSession" object:self];
                            return;
                        }
                            
                        default:
                            // Can get invoked in case of NSModalResponseStop=-1000 or NSModalResponseAbort=-1001
                        {
                            DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Canceling session with enabled screen proctoring.", (long)answer);
                            [self requestedRestart];
                            return;
                        }
                    }
                };
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))remoteProctoringDisclaimerHandler];
                return;
            }
        } else {
            self.previousSessionScreenProctoringEnabled = NO;
        }
        conditionallyStartScreenProctoring();
    };
    
    if (browserMediaCaptureMicrophone ||
        browserMediaCaptureCamera) {
        
        if (@available(macOS 10.14, *)) {
            AVAuthorizationStatus audioAuthorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
            AVAuthorizationStatus videoAuthorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (((browserMediaCaptureMicrophone && (audioAuthorization != AVAuthorizationStatusAuthorized)) ||
                 (browserMediaCaptureCamera && (videoAuthorization != AVAuthorizationStatusAuthorized)))) {
                
                NSMutableArray <AVMediaType> *authorizationAccessRequests = [NSMutableArray new];
                
                NSString *microphone = (proctoringSession || browserMediaCaptureMicrophone) && audioAuthorization != AVAuthorizationStatusAuthorized ? NSLocalizedString(@"microphone", @"") : @"";
                NSString *camera = @"";
                if ((proctoringSession || browserMediaCaptureCamera) && videoAuthorization != AVAuthorizationStatusAuthorized) {
                    camera = [NSString stringWithFormat:@"%@%@", NSLocalizedString(@"camera", @""), microphone.length > 0 ? NSLocalizedString(@" and ", @"") : @""];
                    [authorizationAccessRequests addObject:AVMediaTypeVideo];
                }
                if (microphone.length > 0) {
                    [authorizationAccessRequests addObject:AVMediaTypeAudio];
                }
                NSString *permissionsRequiredFor = [NSString stringWithFormat:@"%@%@%@",
                                                    proctoringSession ? NSLocalizedString(@"remote proctoring", @"") : @"",
                                                    proctoringSession && webApplications ? NSLocalizedString(@" and ", @"") : @"",
                                                    webApplications ? NSLocalizedString(@"web applications", @"") : @""];
                NSString *resolveSuggestion;
                NSString *resolveSuggestion2;
                NSString *message;
                if ((browserMediaCaptureCamera && videoAuthorization == AVAuthorizationStatusDenied) ||
                    (browserMediaCaptureMicrophone && audioAuthorization == AVAuthorizationStatusDenied)) {
                    resolveSuggestion = NSLocalizedString(@"in System Preferences ", @"");
                    resolveSuggestion2 = [NSString stringWithFormat:NSLocalizedString(@"return to %@ and re", @""), SEBShortAppName];
                } else {
                    resolveSuggestion = @"";
                    resolveSuggestion2 = @"";
                }
                if ((browserMediaCaptureCamera && videoAuthorization == AVAuthorizationStatusRestricted) ||
                    (browserMediaCaptureMicrophone && audioAuthorization == AVAuthorizationStatusRestricted)) {
                    message = [NSString stringWithFormat:NSLocalizedString(@"For this session, %@%@ access for %@ is required. On this device, %@%@ access is restricted. Ask your IT support to provide you a device without these restrictions.", @""), camera, microphone, permissionsRequiredFor, camera, microphone];
                } else {
                    message = [NSString stringWithFormat:NSLocalizedString(@"For this session, %@%@ access for %@ is required. You need to authorize %@%@ access %@before you can %@start the session.", @""), camera, microphone, permissionsRequiredFor, camera, microphone, resolveSuggestion, resolveSuggestion2];
                }
                NSString *firstButtonTitle = ((browserMediaCaptureCamera && videoAuthorization == AVAuthorizationStatusDenied) ||
                                              (browserMediaCaptureMicrophone && audioAuthorization == AVAuthorizationStatusDenied)) ? NSLocalizedString(@"System Preferences", @"") : NSLocalizedString(@"OK", @"");
                
                NSAlert *modalAlert = [self newAlert];
                [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"Permissions Required for %@", @""), permissionsRequiredFor.localizedCapitalizedString]];
                [modalAlert setInformativeText:message];
                [modalAlert addButtonWithTitle:firstButtonTitle];
                if (NSUserDefaults.userDefaultsPrivate) {
                    [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
                }
                [modalAlert setAlertStyle:NSAlertStyleCritical];
                
                // Block for requesting access to camera and microphone
                void (^permissionsForProctoringHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch(answer)
                    {
                        case NSAlertFirstButtonReturn:
                        {
                            if ((browserMediaCaptureCamera && videoAuthorization == AVAuthorizationStatusDenied) ||
                                (browserMediaCaptureMicrophone && audioAuthorization == AVAuthorizationStatusDenied)) {
                                [[NSWorkspace sharedWorkspace] openURL: [NSURL URLWithString:pathToSecurityPrivacyPreferences]];
                                [[NSNotificationCenter defaultCenter]
                                 postNotificationName:@"requestQuitSEBOrSession" object:self];
                                return;
                            }
                            [AVCaptureDevice requestAccessForMediaType:authorizationAccessRequests[0] completionHandler:^(BOOL granted) {
                                if (granted){
                                    DDLogInfo(@"Granted access to %@", authorizationAccessRequests[0]);
                                    
                                    if (authorizationAccessRequests.count > 1) {
                                        [AVCaptureDevice requestAccessForMediaType:authorizationAccessRequests[1] completionHandler:^(BOOL granted) {
                                            if (granted){
                                                DDLogInfo(@"Granted access to %@", authorizationAccessRequests[1]);
                                                
                                                run_on_ui_thread(conditionallyStartProctoring);
                                                
                                            } else {
                                                DDLogError(@"Not granted access to %@", authorizationAccessRequests[1]);
                                                [[NSNotificationCenter defaultCenter]
                                                 postNotificationName:@"requestQuitSEBOrSession" object:self];
                                            }
                                        }];
                                    } else {
                                        run_on_ui_thread(conditionallyStartProctoring);
                                    }
                                    return;
                                    
                                } else {
                                    DDLogError(@"Not granted access to %@", authorizationAccessRequests[0]);
                                    [[NSNotificationCenter defaultCenter]
                                     postNotificationName:@"requestQuitSEBOrSession" object:self];
                                }
                            }];
                            return;
                        }
                            
                        case NSAlertSecondButtonReturn:
                        {
                            [[NSNotificationCenter defaultCenter]
                             postNotificationName:@"requestQuitSEBOrSession" object:self];
                            return;
                        }
                            
                        default:
                            // Can get invoked in case of NSModalResponseStop=-1000 or NSModalResponseAbort=-1001
                        {
                            DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Canceling session with enabled remote proctoring.", (long)answer);
                            [self requestedRestart];
                            return;
                        }
                    }
                    
                };
                // End of Block
                
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))permissionsForProctoringHandler];
                return;
                
            } else {
                run_on_ui_thread(conditionallyStartProctoring);
                return;
            }
        } else {
            run_on_ui_thread(conditionallyStartProctoring);
            return;
        }
    } else {
        self.previousSessionZoomEnabled = NO;
    }
    // Continue starting the exam session
    run_on_ui_thread(conditionallyStartProctoring);
}


- (void) conditionallyStartAACWithCallback:(id)callback selector:(SEL)selector
{
    if (!_conditionalInitAfterProcessesChecked) {
        _conditionalInitAfterProcessesChecked = YES;
        /// Early kiosk mode setup (as these actions might take some time)
        
        /// When running on macOS 10.15.4 or newer, use AAC
        if (@available(macOS 10.15.4, *)) {
            NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
            DDLogDebug(@"Running on macOS 10.15.4 or newer, may use AAC if allowed in current settings.");
            [self updateAACAvailablility];
            DDLogDebug(@"_isAACEnabled == true, attempting to close cap (background covering) windows, which might have been open from a previous SEB session.");
            [self closeCapWindows];
            DDLogInfo(@"isAACEnabled = %hhd", _isAACEnabled);
            if (_isAACEnabled == YES && _wasAACEnabled == NO) {
                void (^startAssessmentMode)(void) =
                ^{
                    NSApp.presentationOptions |= (NSApplicationPresentationDisableForceQuit | NSApplicationPresentationHideDock);
                    DDLogDebug(@"_isAACEnabled = true && _wasAACEnabled == false");
                    AssessmentModeManager *assessmentModeManager = [[AssessmentModeManager alloc] initWithCallback:callback selector:selector fallback:NO];
                    self.assessmentModeManager = assessmentModeManager;
                    self.assessmentModeManager.delegate = self;
                    NSArray *permittedProcesses = [ProcessManager sharedProcessManager].permittedProcesses;
                    AEAssessmentConfiguration *configuration = [[AEAssessmentConfiguration alloc] initWithPermittedApplications:permittedProcesses];
                    if (@available(macOS 12.0, *)) {
                        if (permittedProcesses.count > 0 &&
                            configuration.configurationsByApplication.count != permittedProcesses.count) {
                            // Not all permitted applications were found or could be started, inform user and quit
                            DDLogError(@"Some permitted apps were not available, SEB will quit");
                            [self showModalQuitAlertTitle:NSLocalizedString(@"Additional Applications Not Available", @"")
                                                     text:[NSString stringWithFormat:@"%@\n%@\n%@", NSLocalizedString(@"This exam session requires the following additional applications to be available:", @""), [permittedProcesses valueForKeyPath:@"title"] , [NSString stringWithFormat:NSLocalizedString(@"%@ will quit now, install the required apps and then restart this exam.", @""), SEBShortAppName]]];
                            return;
                        }
                        if (permittedProcesses.count > 0 &&
                            ![self.assessmentConfigurationManager removeSavedAppWindowStateWithPermittedApplications:permittedProcesses]) {
                            DDLogError(@"Could not remove saved window state for permitted apps, SEB will quit");
                            [self showModalQuitAlertTitle:NSLocalizedString(@"Could Not Access Data of Additional Apps", @"")
                                                     text:[NSString stringWithFormat:NSLocalizedString(@"This exam session requires using additional applications. You have to allow access to their data, as %@ has to remove the saved state of previously open document windows in these apps (%@ is not accessing any of your data created in these apps). %@ will quit now, restart the exam and grant access to the data of additional apps next time.", @""), SEBShortAppName, SEBShortAppName, SEBShortAppName]];
                            return;
                        }
                    }
//                    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"]) {
//                        if ([configuration respondsToSelector: NSSelectorFromString(@"setAllowsScreenshots:")]) {
//                            DDLogDebug(@"AAC with screen proctoring enabled: Use new API to allow screen shots");
//
//                            SEL selector = NSSelectorFromString(@"setAllowsScreenshots:");
//                            IMP imp = [configuration methodForSelector:selector];
//                            void (*func)(id, SEL, BOOL) = (void *)imp;
//                            func(configuration, selector, YES);
//                        } else {
//                            DDLogWarn(@"AAC with screen proctoring enabled: API to allow screen shots is not available.");
//                        }
//                    }
                    NSError *beginError = [self.assessmentModeManager beginAssessmentModeWithConfiguration:configuration];
                    if (beginError) {
                        DDLogError(@"%s: Failed to begin AAC Assessment Mode: %@", __FUNCTION__, beginError);
                        [self assessmentSessionDidEndWithCallback:callback selector:selector quittingToAssessmentMode:NO];
                    }
                };
                
                // Save current string from pasteboard for pasting start URL in Preferences Window
                // and clear pasteboard (latter acutally isn't necessary for AAC)
                [self clearPasteboardSavingCurrentString];
                
                if (@available(macOS 12.1, *)) {
                    // DNS pre-pinning not necessary on macOS 12.1 or newer, as the AAC bug is fixed there
                } else {
                    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_aacDnsPrePinning"]) {
                        NSArray *permittedDomains = SEBURLFilter.sharedSEBURLFilter.permittedDomains;
                        if (permittedDomains.count == 0) {
                            NSString *urlText = self.sessionState.startURL.absoluteString;
                            if (urlText.length == 0) {
                                urlText = SEBStartPage;
                            }
                            NSURL *startURL = [NSURL URLWithString:urlText];
                            permittedDomains = @[startURL.host];
                        }
                        BOOL result;
                        for (NSString *permittedDomain in permittedDomains) {
                            NSString *host = permittedDomain;
                            if ([permittedDomain hasPrefix:@"."] && permittedDomain.length > 1) {
                                host = [permittedDomain substringFromIndex:1];
                            }
                            CFHostRef hostRef;
                            hostRef = CFHostCreateWithName(kCFAllocatorDefault, (__bridge CFStringRef)host);
                            if (hostRef) {
                                result = CFHostStartInfoResolution(hostRef, kCFHostAddresses, NULL); // pass an error instead of NULL here to find out why it failed
                                if (result) {
                                    DDLogDebug(@"Performed DNS pre-pinning of host %@", host);
                                } else {
                                    DDLogDebug(@"DNS pre-pinning of host %@ failed", host);
                                }
                            }
                        }
                    }
                }
                // Request Location Services (for Wi-Fi SSID) now, right before the assessment
                // session begins: AAC is currently OFF (fresh start, or the previous session
                // was just ended when reconfiguring), so the prompt is reachable and the student
                // can open System Settings. Blocks until granted/denied/skipped, then starts AAC.
                // No-op if hideWiFiControls is set or access is already granted.
                [self requestLocationServicesAuthorizationWithContinuation:^{
                    startAssessmentMode();
                }];
                return;
            } else if (_isAACEnabled == NO && _wasAACEnabled == YES) {
                DDLogDebug(@"_isAACEnabled = false && _wasAACEnabled == true");
                [self.assessmentModeManager endAssessmentModeWithCallback:callback selector:selector quittingToAssessmentMode:NO];
                return;
            } else if (_isAACEnabled == YES && _wasAACEnabled == YES) {
                // AAC session is already running and remains active after reconfiguring settings.
                // As an AEAssessmentSession's configuration cannot be changed while it is running,
                // we have to end the current session and start a new one with the reconfigured
                // AEAssessmentConfiguration (built from the updated permitted processes) so that
                // changed per-app properties like allowsNetworkAccess take effect.
                DDLogDebug(@"_isAACEnabled = true && _wasAACEnabled == true: ending running AAC session to restart it with reconfigured settings");
                _restartingAACForReconfigure = YES;
                [self.assessmentModeManager endAssessmentModeWithCallback:callback selector:selector quittingToAssessmentMode:NO];
                return;
            }
        } else {
            _isAACEnabled = NO;
        }
    }
    // For a classic-kiosk reconfigure, request Location Services (for the Wi-Fi SSID) now, before the
    // session continues. The AAC path above already does this for assessment sessions, and the
    // initial classic launch does it in -didFinishLaunching…; a classic→classic (or AAC→classic, or
    // deployed-client-settings) reconfigure otherwise never requests it, so the reconfigured
    // session's Wi-Fi controls would show "access not granted" with no prompt. AAC is off here, so
    // the prompt / System Settings is reachable (the kiosk mode is temporarily downgraded for the
    // dialog). No-op if hideWiFiControls is set or access is already granted. Gated to a reconfigure
    // (_restarting) so it isn't requested twice on the initial classic launch.
    if (_isAACEnabled == NO && _restarting) {
        [self requestLocationServicesAuthorizationWithContinuation:^{
            [self initSEBProcessesCheckedWithCallback:callback selector:selector];
        }];
        return;
    }
    [self initSEBProcessesCheckedWithCallback:callback selector:selector];
}


/// Assessment Mode Delegate Methods

- (void) assessmentSessionWillBegin
{
    DDLogDebug(@"%s", __FUNCTION__);
    [self.hudController showHUDProgressIndicator];
}

- (void) assessmentSessionWillEnd
{
    DDLogDebug(@"%s", __FUNCTION__);
    [self.hudController showHUDProgressIndicator];
}

- (void) assessmentSessionDidBeginWithCallback:(id)callback
                                      selector:(SEL)selector
                                      fallback:(BOOL)fallback
{
    _isAACEnabled = YES;
    _wasAACEnabled = YES;
    [NSMenu setMenuBarVisible:NO];
    [self.hudController hideHUDProgressIndicator];
    [self.assessmentConfigurationManager autostartAppsWithPermittedApplications:[ProcessManager sharedProcessManager].permittedProcesses];
    [self initSEBProcessesCheckedWithCallback:callback selector:selector];
}

- (void) assessmentSessionFailedToBeginWithError:(NSError *)error
                                        callback:(id)callback
                                        selector:(SEL)selector
                                        fallback:(BOOL)fallback
{
    [self.hudController hideHUDProgressIndicator];
    DDLogError(@"Could not start AAC Assessment Mode, falling back to SEB kiosk mode. Error: %@", error);
    // Use SEB kiosk mode
    _overrideAAC = YES;
    _isAACEnabled = NO;
    _wasAACEnabled = NO;
    [self initSEBProcessesCheckedWithCallback:callback selector:selector];
}


- (void) assessmentSessionDidEndWithCallback:(id)callback
                                    selector:(SEL)selector
                    quittingToAssessmentMode:(BOOL)quittingToAssessmentMode
{
    _wasAACEnabled = NO;
    [self.hudController hideHUDProgressIndicator];
    if (_isTerminating) {
        DDLogDebug(@"%s, continue with callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
        IMP imp = [callback methodForSelector:selector];
        void (*func)(id, SEL) = (void *)imp;
        func(callback, selector);
    } else if (_checkingPermissionsAfterAACEnd) {
        _checkingPermissionsAfterAACEnd = NO;
        DDLogDebug(@"%s: AAC ended for permissions check, re-running the permission phase (from processes-checked) with callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
        // Resume from the start of the permission phase so FDA and folder-access checks (in
        // -conditionallyInitSEBProcessesChecked…) also run with AAC off, not only the media/
        // screen/accessibility checks in -conditionallyInitSEBPermissionsCheck….
        [self conditionallyInitSEBProcessesCheckedWithCallback:callback selector:selector];
    } else if (_restartingAACForReconfigure) {
        _restartingAACForReconfigure = NO;
        DDLogDebug(@"%s: AAC ended for reconfiguration, restarting AAC session with reconfigured settings, callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
        // Allow conditionallyStartAAC... to run its body again (it guards on this flag)
        _conditionalInitAfterProcessesChecked = NO;
        // _wasAACEnabled is now NO, so conditionallyStartAAC... will build a fresh
        // AEAssessmentConfiguration and begin a new assessment session
        [self conditionallyStartAACWithCallback:callback selector:selector];
    } else {
        DDLogDebug(@"%s, continue with [self initSEBProcessesCheckedWithCallback:%@ selector: %@]", __FUNCTION__, callback, NSStringFromSelector(selector));
        [self initSEBProcessesCheckedWithCallback:callback selector:selector];
    }
}

- (void) assessmentSessionWasInterruptedWithError:(NSError *)error
{
    [self.hudController hideHUDProgressIndicator];
    DDLogError(@"AAC Assessment Mode was interrupted with error: %@", error);
    
    // Lock the exam down
    
    // Save current time for information about when Guided Access was switched off
    _didResignActiveTime = [NSDate date];
    
    // If there wasn't a lockdown covering view openend yet, initialize it
    [self openLockdownWindows];
    [self appendErrorString:[NSString stringWithFormat:@"%@%@!\n", NSLocalizedString(@"Assessment Mode was interrupted with error: ", @""), error] withTime:_didResignActiveTime repeated:NO];
}


void run_on_ui_thread(dispatch_block_t block)
{
    if ([NSThread isMainThread])
        block();
    else
        dispatch_sync(dispatch_get_main_queue(), block);
}


- (void) initSEBProcessesCheckedWithCallback:(id)callback selector:(SEL)selector
{
    if (_openingSettings) {
        DDLogDebug(@"OpeningSettings = true, abort %s", __FUNCTION__);
        return;
    }
    DDLogDebug(@"%s callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
    
    /// Early kiosk mode setup (as these actions might take some time)
    
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if (_isAACEnabled == NO) {
        DDLogDebug(@"%s: isAACEnabled = false, using SEB kiosk mode", __FUNCTION__);
        
        // Hide all other applications
        [[NSWorkspace sharedWorkspace] performSelectorOnMainThread:@selector(hideOtherApplications)
                                                        withObject:NULL waitUntilDone:YES];        
    }
    allowScreenCapture = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowScreenCapture"];
    allowDictionaryLookup = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDictionaryLookup"];
    allowOpenAndSavePanel = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowOpenAndSavePanel"];
    allowShareSheet = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowShareSheet"];
    voiceOverDisabled = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_accessibilityFeatureVoiceOver"] == AccessibilityFeaturePolicyDisable;
    allowSpellCheck = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowSpellCheck"];

    // Switch off display mirroring and find main active screen according to settings
    [self conditionallyTerminateDisplayMirroring];
    
    if (_isAACEnabled == NO) {
        
        // Switch off Siri and dictation if not allowed in settings
        [self conditionallyDisableSpeechInput];
        
        // Disable Spotlight clipboard history in non-AAC lockdown mode
        [self conditionallyDisablePasteboardHistory];
        
        // Disable Live Activities from iPhone in non-AAC lockdown mode
        [self conditionallyDisableRemoteLiveActivities];
        
        // Switch off TouchBar features
        [self disableTouchBarFeatures];
        
        // Switch to kiosk mode by setting the proper presentation options
        [self setElevateWindowLevels];
        [self startKioskMode];
        
        // Clear pasteboard and save current string for pasting start URL in Preferences Window
        [self clearPasteboardSavingCurrentString];
        
        // Check if the Force Quit window is open
        if (![self forceQuitWindowCheckContinue]) {
            return;
        }
        
        // Run watchdog event for windows and events which need to be observed
        // on the main (UI!) thread once, to initialize
        dispatch_async(dispatch_get_main_queue(), ^{
            [self windowWatcher];
        });
    }
    
    /// Update URL filter flags and rules
    [[SEBURLFilter sharedSEBURLFilter] updateFilterRulesWithStartURL:self.startURL];
    // Update URL filter ignore rules
    [[SEBURLFilter sharedSEBURLFilter] updateIgnoreRuleList];
    
    // Set up and open SEB Dock
    [self openSEBDock];
    self.browserController.dockController = self.dockController;
    self.dockController.dockButtonDelegate = self;
        
    // Continue starting the exam session
    IMP imp = [callback methodForSelector:selector];
    void (*func)(id, SEL) = (void *)imp;
    func(callback, selector);
}


- (void) startSystemMonitoring
{
    // Get all running processes, including daemons
    NSArray *allRunningProcesses = [self getProcessArray];
    NSArray *allRunningProcessNames = [allRunningProcesses valueForKey:@"name"];
    // Log the process names deduplicated (and sorted) to avoid the long list of duplicate
    // names from multi-process apps (e.g. many "com.apple.WebKit.WebContent"). The full
    // allRunningProcessNames array (with duplicates) is still used for the containsObject:
    // checks below.
    NSArray *uniqueRunningProcessNames = [[[NSSet setWithArray:allRunningProcessNames] allObjects] sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    DDLogInfo(@"There are %lu running BSD processes (%lu unique names): \n%@", (unsigned long)allRunningProcessNames.count, (unsigned long)uniqueRunningProcessNames.count, uniqueRunningProcessNames);
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    allowDictation = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDictation"];

    if (_isAACEnabled == NO) {
        // Check for activated screen sharing if settings demand it
        allowScreenSharing = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowScreenSharing"] &&
        ![preferences secureBoolForKey:@"org_safeexambrowser_SEB_screenSharingMacEnforceBlocked"];
        allowSiri = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowSiri"];
        
        if (!allowScreenSharing &&
            ([allRunningProcessNames containsObject:screenSharingAgent] ||
             [allRunningProcessNames containsObject:AppleVNCAgent]))
        {
            // Screen sharing is active
            DDLogError(@"Screen Sharing Detected, SEB will quit");
            [self showModalQuitAlertTitle:NSLocalizedString(@"Screen Sharing Detected!", @"")
                                     text:[NSString stringWithFormat:@"%@\n\n%@",
                                           [NSString stringWithFormat:NSLocalizedString(@"You are not allowed to have screen sharing active while running %@. Restart %@ after switching screen sharing off.", @""), SEBShortAppName, SEBShortAppName],
                                           [NSString stringWithFormat:NSLocalizedString(@"To avoid that %@ locks itself during an exam when it detects that screen sharing started, it's best to switch off 'Screen Sharing' and 'Remote Management' in System Settings/Sharing. You can also ask your network administrators to block ports used for the VNC protocol.", @""), SEBShortAppName]]];
            return;
        }
        
        if (!allowSiri &&
            [allRunningProcessNames containsObject:SiriService] &&
            [[preferences valueForDefaultsDomain:SiriDefaultsDomain key:SiriDefaultsKey] boolValue])
        {
            // Siri is active
            DDLogError(@"Siri Detected, SEB will quit");
            [self showModalQuitAlertTitle:NSLocalizedString(@"Siri Detected!", @"")
                                     text:[NSString stringWithFormat:NSLocalizedString(@"You are not allowed to have Siri enabled while running %@. Restart %@ after switching Siri off in System Settings/Siri.", @""), SEBShortAppName, SEBShortAppName]];
            return;
        }
        
        if (!allowDictation &&
            [allRunningProcessNames containsObject:DictationProcess] &&
            ([[preferences valueForDefaultsDomain:DictationDefaultsDomain key:DictationDefaultsKey] boolValue] ||
             [[preferences valueForDefaultsDomain:RemoteDictationDefaultsDomain key:RemoteDictationDefaultsKey] boolValue]))
        {
            // Dictation is active
            DDLogError(@"Dictation Detected, SEB will quit");
            [self showModalQuitAlertTitle:NSLocalizedString(@"Dictation Detected!", @"")
                                     text:[NSString stringWithFormat:NSLocalizedString(@"You are not allowed to have dictation enabled while running %@. Restart %@ after switching dictation off in System Settings/Keyboard/Dictation.", @""), SEBShortAppName, SEBShortAppName]];
            return;
        }
    }
    [self startProcessWatcher];
    [self startWindowWatcher];
}


- (void)showModalQuitAlertTitle:(NSString *)title text:(NSString *)text
{
    NSAlert *modalAlert = [self newAlert];
    [modalAlert setMessageText:title];
    [modalAlert setInformativeText:text];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
    [modalAlert setAlertStyle:NSAlertStyleCritical];
    void (^quitAlertConfirmed)(NSModalResponse) = ^void (NSModalResponse answer) {
        DDLogDebug(@"%s: %@: NSModalResponse: %ld", __FUNCTION__, title, (long)answer);
        [self removeAlertWindow:modalAlert.window];
        [self requestedExit:nil]; // Quit SEB
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))quitAlertConfirmed];
}


#pragma mark - After Start Initialization

// Perform actions which require that SEB has finished setting up and has opened its windows
- (void) performAfterStartActions:(NSNotification *)notification
{
    DDLogDebug(@"%s", __FUNCTION__);
    DDLogInfo(@"Performing after start actions");
    
    if (_isAACEnabled == NO) {
        // Check for command key being held down
        [self appSwitcherCheck];
        
        // Reinforce the kiosk mode
        [self requestedReinforceKioskMode:nil];
    }
    
    if ([[MyGlobals sharedMyGlobals] preferencesReset] == YES) {
        DDLogError(@"Presenting alert for 'Local SEB settings have been reset' (which was triggered before)");
        [self presentPreferencesCorruptedError];
    }
    
    if (_isAACEnabled == NO) {
        // Check if the Force Quit window is open
        if (![self forceQuitWindowCheckContinue]) {
            return;
        }
    }
    
    if ([MyGlobals sharedMyGlobals].reconfiguredWhileStarting) {
        // Show alert that SEB was reconfigured
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"%@ Re-Configured", @""), SEBShortAppName]];
         [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"New settings have been saved, they will be used when you start %@ next time again. Do you want to continue working with %@ or quit for now?", @""), SEBShortAppName, SEBShortAppName]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Continue", @"")];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
        void (^reconfiguredAnswer)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            switch(answer)
            {
                case NSAlertFirstButtonReturn:
                    
                    break; //Continue running SEB
                    
                case NSAlertSecondButtonReturn:
                {
                    [self performSelector:@selector(requestedExit:) withObject: nil afterDelay: 3];
                }
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))reconfiguredAnswer];
    }
    
    // Set flag that SEB is initialized: Now showing alerts is allowed
    [[MyGlobals sharedMyGlobals] setFinishedInitializing:YES];
}


#pragma mark - Logger Initialization

// Initializes a temporary logger unconditionally with the Debug log level
// and the standard log file path, so SEB can log startup events before
// settings are initialized
- (void) initializeTemporaryLogger
{
    // Log startup events at Debug level until the log level from the current settings is
    // applied later (see -initializeLogger). The global dynamic log level (ddLogLevel) is
    // otherwise still at its initial value at this point, which doesn't include Info, so the
    // Info startup lines below (the "STARTING UP SEB" header and the system info) would be
    // dropped and the log would appear to start only at the first Warning (e.g. the
    // "DCAppAttestService is not available" line logged during -setSEBDefaults).
    [[MyGlobals sharedMyGlobals] setDDLogLevel:SEBLogLevelDebug];

    _myLogger = [MyGlobals initializeFileLoggerWithDirectory:nil];
    [DDLog addLogger:_myLogger];
    
    DDLogInfo(@"---------- STARTING UP SEB - INITIALIZE SETTINGS -------------");
    DDLogInfo(@"(log continues in the same file if the current settings keep the default log directory, otherwise in another file in the configured directory)");
    DDLogInfo(@"Temporary startup log directory: %@", _myLogger.logFileManager.logsDirectory);
    [MyGlobals logSystemInfo];
}

- (void) initializeLogger
{
    // Initialize file logger if logging enabled
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableLogging"] == NO) {
        [DDLog removeLogger:_myLogger];
        _myLogger = nil;
        if ([preferences secureIntegerForKey:@"org_safeexambrowser_SEB_sebMode"] == sebModeSebServer) {
            [DDLog removeLogger:ServerLogger.sharedInstance];
        }
    } else {
        // Set log directory (nil = default log directory): Follows symbolic links/aliases of the
        // configured directory and falls back to the default directory if it isn't accessible
        NSString *logPath = [self resolvedConfiguredLogDirectoryPath];
        // Only switch the file logger when the resolved log directory actually differs from the
        // one the current logger (e.g. the temporary startup logger set up in
        // -initializeTemporaryLogger) is already writing to. Creating a new DDFileLogger rolls a
        // new log file, so recreating it unconditionally split the startup log (including the
        // early client-settings reconfigure logged during -init) from the rest of the session.
        // Keeping the same logger when the directory is unchanged (typically the default log
        // directory) keeps the whole session in one continuous file.
        DDFileLogger *candidateLogger = [MyGlobals initializeFileLoggerWithDirectory:logPath];
        if (_myLogger && [_myLogger.logFileManager.logsDirectory isEqualToString:candidateLogger.logFileManager.logsDirectory]) {
            // Same directory: keep the existing logger so logging continues in the same file.
        } else {
            [DDLog removeLogger:_myLogger];
            _myLogger = candidateLogger;
            [DDLog addLogger:_myLogger];
        }
        
        if ([preferences secureIntegerForKey:@"org_safeexambrowser_SEB_sebMode"] == sebModeSebServer ||
            _establishingSEBServerConnection || _sebServerConnectionEstablished) {
            if (![DDLog.allLoggers containsObject:ServerLogger.sharedInstance]) {
                [DDLog addLogger:ServerLogger.sharedInstance];
                ServerLogger.sharedInstance.delegate = self;
            }
        }
        
        DDLogInfo(@"---------- INITIALIZING SEB - STARTING SESSION -------------");
        DDLogInfo(@"Log directory: %@%@", _myLogger.logFileManager.logsDirectory, (logPath == nil) ? @" (default)" : @" (from settings)");
        [MyGlobals logSystemInfo];
    }
}


// Returns the path of the log directory to use according to the logDirectoryOSX setting
// or nil if the default log directory should be used (no directory configured or the
// configured directory isn't accessible). Symbolic links and Finder aliases in the configured
// path are followed, e.g. when ~/Documents is redirected to a cloud storage location)
// A not yet existing directory is created.
- (NSString *) resolvedConfiguredLogDirectoryPath
{
    NSString *logPath = [[NSUserDefaults standardUserDefaults] secureStringForKey:@"org_safeexambrowser_SEB_logDirectoryOSX"];
    if (logPath.length == 0) {
        // No log directory indicated: We use the standard one
        return nil;
    }
    NSURL *configuredLogDirectory = [NSURL fileURLWithPath:[logPath stringByExpandingTildeInPath] isDirectory:YES];
    NSURL *logDirectory = [MyGlobals resolvedDirectoryURL:configuredLogDirectory];
    if (![logDirectory.path isEqualToString:configuredLogDirectory.path]) {
        DDLogInfo(@"Configured log directory %@ is redirected, using the resolved directory %@.", configuredLogDirectory.path, logDirectory.path);
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fileManager fileExistsAtPath:logDirectory.path isDirectory:&isDirectory]) {
        // The configured directory doesn't exist yet: Try to create it
        NSError *error;
        if ([fileManager createDirectoryAtURL:logDirectory withIntermediateDirectories:YES attributes:nil error:&error]) {
            isDirectory = YES;
        } else {
            DDLogError(@"Could not create configured log directory %@ (error: %@).", logDirectory.path, error);
        }
    }
    if (isDirectory && [self directoryIsAccessible:logDirectory directoryType:@"log"]) {
        return logDirectory.path;
    }
    DDLogError(@"Configured log directory %@ isn't accessible, using the default log directory instead.", logDirectory.path);
    return nil;
}


- (void) sendLogEventWithLogLevel:(NSUInteger)logLevel
                        timestamp:(NSString *)timestamp
                     numericValue:(double)numericValue
                          message:(NSString *)message
{
    [self.serverController sendLogEventWithLogLevel:logLevel timestamp:timestamp numericValue:numericValue message:message];
}


#pragma mark - Process Monitoring

- (NSArray *) getProcessNameArray {
    NSMutableArray *ProcList = [[NSMutableArray alloc] init];
    
    kinfo_proc *mylist;
    size_t mycount = 0;
    mylist = (kinfo_proc *)malloc(sizeof(kinfo_proc));
    GetBSDProcessList(&mylist, &mycount);
    BOOL numberRunningBSDProcessesChanged = false;
    if ((NSUInteger)mycount != lastNumberRunningBSDProcesses) {
        numberRunningBSDProcessesChanged = true;
        lastNumberRunningBSDProcesses = (NSUInteger)mycount;
        DDLogVerbose(@"There are %lu running BSD processes.", (unsigned long)lastNumberRunningBSDProcesses);
    }
    int k;
    for(k = 0; k < mycount; k++) {
        kinfo_proc *proc = NULL;
        proc = &mylist[k];
        pid_t processPID = proc-> kp_proc.p_pid;
        NSString * processName = [self getProcessName:processPID];
        [ProcList addObject:processName];
        if (numberRunningBSDProcessesChanged) {
            DDLogVerbose(@"PID: %d - Name: %s", proc->kp_proc.p_pid, proc-> kp_proc.p_comm);
        }
    }
    free(mylist);
    
    return ProcList;
}


- (NSArray <NSDictionary *>*) getProcessArray {
    NSMutableArray *ProcList = [[NSMutableArray alloc] init];
    
    kinfo_proc *mylist;
    size_t mycount = 0;
    mylist = (kinfo_proc *)malloc(sizeof(kinfo_proc));
    GetBSDProcessList(&mylist, &mycount);
    BOOL numberRunningBSDProcessesChanged = false;
    if ((NSUInteger)mycount != lastNumberRunningBSDProcesses) {
        numberRunningBSDProcessesChanged = true;
        lastNumberRunningBSDProcesses = (NSUInteger)mycount;
        DDLogVerbose(@"There are %lu running BSD processes.", (unsigned long)lastNumberRunningBSDProcesses);
    }
    NSDictionary *processDetails;
    int k;
    for(k = 0; k < mycount; k++) {
        kinfo_proc *proc = NULL;
        proc = &mylist[k];
        pid_t processPID = proc-> kp_proc.p_pid;
        NSString * processName = [self getProcessName:processPID];
        processDetails = @{
                           @"name" : processName,
                           @"PID" : [NSNumber numberWithInt:processPID]
                           };
        [ProcList addObject:processDetails];
        if (numberRunningBSDProcessesChanged) {
            DDLogVerbose(@"PID: %d - Name: %@", processPID, processName);
        }
    }
    free(mylist);
    
    return ProcList;
}



-(NSString*) getProcessName:(pid_t) pid {
    char executablePath[PROC_PIDPATHINFO_MAXSIZE];
    NSString *executableStringPath = [[NSString alloc] init];
    bzero(executablePath, PROC_PIDPATHINFO_MAXSIZE);
    proc_pidpath(pid, executablePath, sizeof(executablePath));
    if (sizeof(executablePath) > 0) {
        executableStringPath = @(executablePath);
    }
    return executableStringPath.lastPathComponent;
}


// Obsolete
- (NSDictionary *) getProcessDictionary {
    NSMutableDictionary *ProcList = [[NSMutableDictionary alloc] init];
    
    kinfo_proc *mylist;
    size_t mycount = 0;
    mylist = (kinfo_proc *)malloc(sizeof(kinfo_proc));
    GetBSDProcessList(&mylist, &mycount);
    BOOL numberRunningBSDProcessesChanged = false;
    if ((NSUInteger)mycount != lastNumberRunningBSDProcesses) {
        numberRunningBSDProcessesChanged = true;
        lastNumberRunningBSDProcesses = (NSUInteger)mycount;
        DDLogVerbose(@"There are %lu running BSD processes: ", (unsigned long)lastNumberRunningBSDProcesses);
    }
    int k;
    for(k = 0; k < mycount; k++) {
        kinfo_proc *proc = NULL;
        proc = &mylist[k];
        NSString *processName = [NSString stringWithFormat: @"%s",proc-> kp_proc.p_comm];
        if (processName == nil) {
            processName = @"";
        }
        [ ProcList setObject: processName forKey: @"name" ];
        [ ProcList setObject: [NSNumber numberWithInt:proc->kp_proc.p_pid] forKey: @"PID"];
    }
    free(mylist);
    
    if (numberRunningBSDProcessesChanged) {
        DDLogVerbose(@"%@", ProcList);
    }
    return ProcList;
}


typedef struct kinfo_proc kinfo_proc;

static int GetBSDProcessList(kinfo_proc **procList, size_t *procCount)
// Returns a list of all BSD processes on the system.  This routine
// allocates the list and puts it in *procList and a count of the
// number of entries in *procCount.  You are responsible for freeing
// this list (use "free" from System framework).
// On success, the function returns 0.
// On error, the function returns a BSD errno value.
{
    int                 err;
    kinfo_proc *        result;
    bool                done;
    static const int    name[] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    // Declaring name as const requires us to cast it when passing it to
    // sysctl because the prototype doesn't include the const modifier.
    size_t              length;
    
    *procCount = 0;
    
    // We start by calling sysctl with result == NULL and length == 0.
    // That will succeed, and set length to the appropriate length.
    // We then allocate a buffer of that size and call sysctl again
    // with that buffer.  If that succeeds, we're done.  If that fails
    // with ENOMEM, we have to throw away our buffer and loop.  Note
    // that the loop causes use to call sysctl with NULL again; this
    // is necessary because the ENOMEM failure case sets length to
    // the amount of data returned, not the amount of data that
    // could have been returned.
    
    result = NULL;
    done = false;
    do {
        
        // Call sysctl with a NULL buffer.
        
        length = 0;
        err = sysctl( (int *) name, (sizeof(name) / sizeof(*name)) - 1,
                     NULL, &length,
                     NULL, 0);
        if (err == -1) {
            err = errno;
        }
        
        // Allocate an appropriately sized buffer based on the results
        // from the previous call.
        
        if (err == 0) {
            result = malloc(length);
            if (result == NULL) {
                err = ENOMEM;
            }
        }
        
        // Call sysctl again with the new buffer.  If we get an ENOMEM
        // error, toss away our buffer and start again.
        
        if (err == 0) {
            err = sysctl( (int *) name, (sizeof(name) / sizeof(*name)) - 1,
                         result, &length,
                         NULL, 0);
            if (err == -1) {
                err = errno;
            }
            if (err == 0) {
                done = true;
            } else if (err == ENOMEM) {
                free(result);
                result = NULL;
                err = 0;
            }
        }
    } while (err == 0 && ! done);
    
    // Clean up and establish post conditions.
    
    if (err != 0 && result != NULL) {
        free(result);
        result = NULL;
    }
    *procList = result;
    if (err == 0) {
        *procCount = length / sizeof(kinfo_proc);
    }
    
    return err;
}


#pragma mark - Window/Panel Monitoring

// Start the process watcher if it's not yet running
- (void)startProcessWatcher
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    if (!_processWatchTimer) {
        dispatch_source_t newProcessWatchTimer =
        [ProcessManager createDispatchTimerWithInterval:0.25 * NSEC_PER_SEC
                                                 leeway:(0.25 * NSEC_PER_SEC) / 10
                                          dispatchQueue:dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0)
                                          dispatchBlock:^{
            [self processWatcher];
        }];
        _processWatchTimer = newProcessWatchTimer;
    }
}


// Start the process watcher if it's not yet running
- (void)stopProcessWatcher
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    if (_processWatchTimer) {
        dispatch_source_cancel(_processWatchTimer);
        _processWatchTimer = 0;
    }
}


// Start the windows watcher if it's not yet running
- (void)startWindowWatcher
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    if (!_windowWatchTimer) {
        NSDate *dateNextMinute = [NSDate date];
        
        _windowWatchTimer = [[NSTimer alloc] initWithFireDate: dateNextMinute
                                                     interval: 0.25
                                                       target: self
                                                     selector:@selector(windowWatcher)
                                                     userInfo:nil repeats:YES];
        
        NSRunLoop *currentRunLoop = [NSRunLoop currentRunLoop];
        [currentRunLoop addTimer:_windowWatchTimer forMode: NSRunLoopCommonModes];
    }
}


// Start the windows watcher if it's not yet running
- (void)stopWindowWatcher
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    if (_windowWatchTimer) {
        [_windowWatchTimer invalidate];
        _windowWatchTimer = nil;
    }
}


-(void)processWatcher
{
    if (quittingMyself) {
        DDLogDebug(@"App is terminating, skip process watcher");
        return;
    }
    if (checkingRunningProcesses) {
        DDLogDebug(@"Check for prohibited processes still ongoing, return");
        return;
    }
    checkingRunningProcesses = true;
    
    NSDate *lastTimeProcessCheckBeforeSIGSTOP = lastTimeProcessCheck;
    NSTimeInterval timeSinceLastProcessCheck = [lastTimeProcessCheckBeforeSIGSTOP timeIntervalSinceNow];
    if (!_systemSleeping && detectSIGSTOP && -timeSinceLastProcessCheck > 3 && timeSinceLastProcessCheck <= 0) {
        DDLogError(@"Detected SIGSTOP! SEB was stopped for %f seconds", -timeSinceLastProcessCheck);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.SIGSTOPDetected) {
                self.SIGSTOPDetected = YES;
                self->timeProcessCheckBeforeSIGSTOP = lastTimeProcessCheckBeforeSIGSTOP;
                [[NSNotificationCenter defaultCenter]
                 postNotificationName:@"detectedSIGSTOP" object:self];
            }
        });
    }
    
    // Check if not allowed/prohibited processes were activated
    // Get all running processes, including daemons
    NSArray *allRunningProcesses = [self getProcessArray];
    self.runningProcesses = allRunningProcesses;
    NSPredicate *processNameFilter;
    NSArray *filteredProcesses;
    
    // Check for font download process
    if (!_sessionState.allowSwitchToApplications || _isAACEnabled) {
        processNameFilter = [NSPredicate predicateWithFormat:@"name ==[cd] %@ ", fontRegistryUIAgent];
        filteredProcesses = [allRunningProcesses filteredArrayUsingPredicate:processNameFilter];
        if (filteredProcesses.count > 0) {
            if (!fontRegistryUIAgentRunning) {
                fontRegistryUIAgentRunning = YES;
                fontRegistryUIAgentDialogClosed = NO;
                fontRegistryUIAgentSkipDownloadCounter = 20;
            }
            if (fontRegistryUIAgentSkipDownloadCounter > 0 && !fontRegistryUIAgentDialogClosed) {
                
                DDLogWarn(@"%@ is running, and most likely opened dialog to ask user if a font used on the current webpage should be downloaded or skipped. SEB is sending an Event Tap for the key Return (Carriage Return) to close that dialog (invoke default button Skip)", fontRegistryUIAgent);

                if (@available(macOS 10.9, *)) {
                    
                    NSDictionary *options = @{(__bridge id)
                                              kAXTrustedCheckOptionPrompt : @YES};
                    // Check if we're trusted - and the option means "Prompt the user
                    // to trust this app in System Preferences."
                    if (AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                        DDLogDebug(@"SEB is trusted in Privacy / Accessibility");
                        // Now you can use the accessibility APIs
                        DDLogDebug(@"Sending an Event Tap for the key Return (Carriage Return) to close the font donwload dialog (invoking default button Skip)");
                        CGEventPost(kCGSessionEventTap, keyboardEventReturnKey);
                        fontRegistryUIAgentSkipDownloadCounter--;

                    } else {
                        DDLogError(@"SEB is not trusted in Privacy / Accessibility, terminating SEB");
                        
                        // Persist that this event happened and details
                        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
                        [preferences setPersistedSecureBool:YES forKey:fontDownloadAttemptedKey];
                        [preferences setPersistedSecureObject:self.browserController.activeBrowserWindowTitle forKey:fontDownloadAttemptedOnPageTitleKey];
                        [preferences setPersistedSecureObject:[self.browserController placeholderTitleOrURLForActiveWebpage] forKey:fontDownloadAttemptedOnPageURLOrPlaceholderKey];

                        exit(0); //quit SEB
                    }
                } else {
                    // Pre macOS 10.9: Most likely there was no font registry UI agent yet, so this code would be obsolete
                    CGEventPost(kCGSessionEventTap, keyboardEventReturnKey);
                }
                
            } else if (!fontRegistryUIAgentDialogClosed) {
                DDLogError(@"%@ is still running, and the dialog to ask user if a font used on the current webpage should be downloaded or skipped couldn't be closed by SEB. SEB is being force terminated to avoid locking/freezing the Mac completely!", fontRegistryUIAgent);

                exit(0); //quit SEB
            }
        } else {
            if (fontRegistryUIAgentRunning) {
                fontRegistryUIAgentRunning = NO;
                DDLogWarn(@"%@ stopped running", fontRegistryUIAgent);
            }
        }
    }
    // Check for running screen capture process
    if (!allowScreenCapture || _isAACEnabled) {
        NSDictionary *processDetails = nil;
        NSError *error = [self runningProcessCheckForName:screenCaptureAgent inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
        if (processDetails) {
            DDLogDebug(@"Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
        }
    }
    
    if (@available(macOS 13.0, *)) {
        if (!allowDictionaryLookup) {
            NSDictionary *processDetails = nil;
            NSError *error = [self runningProcessCheckForName:lookupQuicklookHelper inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
            if (processDetails) {
                DDLogDebug(@"Lookup is not allowed in settings: Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
                processDetails = nil;
            }

            error = [self runningProcessCheckForName:lookupViewService inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
            if (processDetails) {
                DDLogDebug(@"Lookup is not allowed in settings: Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
            }
        }
    }
    // Kill Passwords menu bar extra if running
    NSDictionary *processDetails = nil;
    NSError *error;
//    error = [self runningProcessCheckForName:PasswordsMenuBarExtraExecutable inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
//    if (processDetails) {
//        DDLogDebug(@"Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
//    }
    
    if (@available(macOS 15.1, *)) {
        // Kill AI Writing Tools if running
        processDetails = nil;
        error = [self runningProcessCheckForName:WritingToolsExecutable inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
        if (processDetails) {
            DDLogDebug(@"Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
        }
    }
    
    // Check for prohibited BSD processes
    NSArray *prohibitedProcesses = [ProcessManager sharedProcessManager].prohibitedBSDProcesses.copy;
    for (NSString *executableName in prohibitedProcesses) {
        // Wildcards are allowed when filtering process names
        processNameFilter = [NSPredicate predicateWithFormat:@"name LIKE %@", executableName];
        filteredProcesses = [allRunningProcesses filteredArrayUsingPredicate:processNameFilter];
        if (filteredProcesses.count > 0) {
            for (NSDictionary *runningProhibitedProcess in filteredProcesses) {
                NSNumber *PID = [runningProhibitedProcess objectForKey:@"PID"];
                [self killProcessWithPID:PID.intValue];
            }
        }
    }

    // Check for prohibited executables matched by full path (non-bundle-ID processes that hold
    // Accessibility permission). prohibitedExecutablePaths is normally empty (populated only when
    // the TCC Accessibility query found path-attributed grants), so skip the per-PID path
    // resolution unless there is something to match.
    NSArray *prohibitedExecutablePaths = [ProcessManager sharedProcessManager].prohibitedExecutablePaths.copy;
    if (prohibitedExecutablePaths.count > 0) {
        for (NSDictionary *runningProcess in allRunningProcesses) {
            NSNumber *PID = [runningProcess objectForKey:@"PID"];
            NSString *runningExecutablePath = [ProcessManager getExecutablePathForPID:PID.intValue].stringByStandardizingPath;
            if (runningExecutablePath.length > 0 &&
                [prohibitedExecutablePaths containsObject:runningExecutablePath]) {
                [self killProcessWithPID:PID.intValue];
            }
        }
    }

    lastTimeProcessCheck = [NSDate date];
    checkingRunningProcesses = NO;
}

- (NSError *)runningProcessCheckForName:(NSString *)name inRunningProcesses:(NSArray **)allRunningProcesses processDetails:(NSDictionary **)processDetails
{
    NSPredicate *processNameFilter = [NSPredicate predicateWithFormat:@"name ==[cd] %@ ", name];
    NSArray *filteredProcesses = [*allRunningProcesses filteredArrayUsingPredicate:processNameFilter];

    NSError *error = nil;
    if (filteredProcesses.count > 0) {
        *processDetails = filteredProcesses[0];
        NSNumber *PID = [*processDetails objectForKey:@"PID"];
        error = [self killProcessWithPID:PID.intValue];
    }
    return error;
}


- (void)windowWatcher
{
    // Check if the font download dialog (if displayed) was successfully closed
    if (fontRegistryUIAgentRunning && !fontRegistryUIAgentDialogClosed) {
        // The dialog was probably displayed and the main thread (and this timer) blocked a while
        // But now the dialog was successfully closed and the main thread is running again
        // stop the process watcher from trying to close the dialog by sending
        // a return key tap
        fontRegistryUIAgentDialogClosed = YES;
        DDLogWarn(@"%@ is still running, but the displayed dialog to ask user if a font used on the current webpage should be downloaded or skipped was most likely closed by SEB.", fontRegistryUIAgent);
    }

    if (checkingForWindows) {
        DDLogDebug(@"Check for prohibited windows still ongoing, returning");
        return;
    }
    checkingForWindows = YES;
    
    if (_isAACEnabled == NO && _wasAACEnabled == NO) {
        CGWindowListOption options;
        BOOL firstScan = NO;
        BOOL fishyWindowWasOpened = NO;
        if (!_systemProcessPIDs) {
            // When this method is called the first time, we scan all windows
            firstScan = YES;
            _systemProcessPIDs = [NSMutableArray new];
            options = kCGWindowListOptionAll;
            fishyWindowWasOpened = YES;

        } else {
            // otherwise only those which are visible (on screen)
            options = kCGWindowListOptionOnScreenOnly; // | kCGWindowListExcludeDesktopElements
        }
        
        NSArray *windowList = CFBridgingRelease(CGWindowListCopyWindowInfo(options, kCGNullWindowID));
        for (NSDictionary *window in windowList) {
            NSString *windowName = [window objectForKey:@"kCGWindowName" ];
            NSString *windowOwner = [window objectForKey:@"kCGWindowOwnerName" ];
    #ifdef DEBUG
            NSString *windowNumber = [window objectForKey:@"kCGWindowNumber" ];
    #endif

            // Close Control Center windows or the Notification Center panel (older macOS versions)
            if ((([windowOwner isEqualToString:@"Notification Center"] && !_sessionState.allowSwitchToApplications) || [windowName isEqualToString:@"NotificationTableWindow"]) &&
                ![_preferencesController preferencesAreOpen]) {
                DDLogWarn(@"Control/Notification Center was opened (owning process name: %@", windowOwner);
                NSArray *notificationCenterSearchResult =[NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.notificationcenterui"];
                if (notificationCenterSearchResult.count > 0) {
                    NSRunningApplication *notificationCenter = notificationCenterSearchResult[0];
                    [notificationCenter forceTerminate];
                }
                continue;
            }
            
            NSString *windowLevelString = [window objectForKey:@"kCGWindowLayer" ];
            NSInteger windowLevel = windowLevelString.integerValue;
            if (windowLevel >= NSMainMenuWindowLevel+2) {
                NSString *windowOwnerPIDString = [window objectForKey:@"kCGWindowOwnerPID"];
                pid_t windowOwnerPID = windowOwnerPIDString.intValue;
                // If this isn't a SEB window
                if (windowOwnerPID != sebPID) {
                    if (![_systemProcessPIDs containsObject:windowOwnerPIDString]) {
                        // If this process isn't in the list of previously scanned and verified
                        // running legit Apple executables
                        NSRunningApplication *appWithPanel = [NSRunningApplication runningApplicationWithProcessIdentifier:windowOwnerPID];
                        NSString *appWithPanelBundleID = appWithPanel.bundleIdentifier;
#ifndef DEBUG
                        DDLogWarn(@"Application %@ with bundle ID %@ has opened a window with level %@", windowOwner, appWithPanelBundleID, windowLevelString);
#endif
    #ifdef DEBUG
                        CGSConnection connection = _CGSDefaultConnection();
                        int workspace;
                        int windowID = windowNumber.intValue;
                        CGSGetWindowWorkspace(connection, windowID, &workspace);
                        DDLogVerbose(@"Window %@ is on space %d", windowName, workspace);
    #endif
                        if (!_sessionState.allowSwitchToApplications && ![_preferencesController preferencesAreOpen]) {
                            if (appWithPanelBundleID && ![appWithPanelBundleID hasPrefix:@"com.apple."]) {
                                // Application hasn't a com.apple. bundle ID prefix
                                // The app which opened the window or panel is no system process
                                if (firstScan) {
                                    DDLogVerbose(@"First scan, don't terminate application %@ (%@)", windowOwner, appWithPanelBundleID);
                                    //[appWithPanel terminate];
                                } else {
                                    DDLogWarn(@"Application %@ is being force terminated because its bundle ID doesn't have the prefix com.apple.", windowOwner);
                                    [self killApplication:appWithPanel];
                                    fishyWindowWasOpened = YES;
                                }
                            } else {
#ifdef DEBUG
                                if ([appWithPanelBundleID isEqualToString:XcodeBundleID]) {
                                    DDLogVerbose(@"Don't terminate application %@ (%@)", windowOwner, appWithPanelBundleID);
                                    [_systemProcessPIDs addObject:windowOwnerPIDString];
                                    continue;
                                }
#else
                                if ([appWithPanelBundleID isEqualToString:FinderBundleID]) {
                                    DDLogWarn(@"Application %@ is being force terminated because it displayed a window in the foreground and this might be used for previewing files!", windowOwner);
                                    [self killProcessWithPID:windowOwnerPID];
                                }
#endif
                                // There is either no bundle ID or the prefix is com.apple.
                                // Check if application with Bundle ID com.apple. is a legit Apple system executable
                                DDLogDebug(@"Check if application %@ (%@) is a signed system executable", windowOwner, appWithPanelBundleID);
                                if ([self signedSystemExecutable:windowOwnerPID]) {
                                    // Cache this executable PID
                                    DDLogDebug(@"Yes, application %@ (%@) is a signed system executable", windowOwner, appWithPanelBundleID);
                                    [_systemProcessPIDs addObject:windowOwnerPIDString];
                                } else {
                                    // The app which opened the window or panel is no system process
                                    if (firstScan) {
                                        DDLogDebug(@"First scan, don't terminate application %@ (%@)", windowOwner, appWithPanelBundleID);
                                        //[appWithPanel terminate];
                                    } else {
                                        DDLogWarn(@"Application %@ is being force terminated because it isn't macOS system software!", windowOwner);
                                        [self killProcessWithPID:windowOwnerPID];
                                        fishyWindowWasOpened = YES;
                                    }
                                }
                            }
                        } else {
#ifndef DEBUG
                            DDLogDebug(@"%@%@don't terminate application %@ (%@)", _sessionState.allowSwitchToApplications ? @"Switching to applications is allowed, " : @"",
                                       _preferencesController.preferencesAreOpen ? @"Preferences are open, " : @"", windowOwner, appWithPanelBundleID);
#endif
                        }
                    }
                }
            }
        }
        if (fishyWindowWasOpened) {
            DDLogVerbose(@"Window list: %@", windowList);
        }
    }
    
    // Check if not allowed/prohibited processes was activated
    // Get all running processes, including daemons
    NSArray *allRunningProcesses = [self.runningProcesses copy];
    
    // Check for activated screen sharing if settings demand it
    if (!_isAACEnabled && _wasAACEnabled == NO && !allowScreenSharing && !self.sessionState.screenSharingCheckOverride &&
        ([allRunningProcesses containsProcessObject:screenSharingAgent] ||
         [allRunningProcesses containsProcessObject:AppleVNCAgent])) {
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedScreenSharing" object:self];
        }
    
    // Check for activated Siri if settings demand it
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if (!_isAACEnabled && _wasAACEnabled == NO && !_startingUp && !allowSiri && !self.sessionState.siriCheckOverride &&
        [allRunningProcesses containsProcessObject:SiriService] &&
        [[preferences valueForDefaultsDomain:SiriDefaultsDomain key:SiriDefaultsKey] boolValue]) {
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedSiri" object:self];
        }
    
    // Check for activated dictation if settings demand it
    if (!_isAACEnabled && _wasAACEnabled == NO && !_startingUp && !allowDictation && !self.sessionState.dictationCheckOverride &&
        [allRunningProcesses containsProcessObject:DictationProcess] &&
        ([[preferences valueForDefaultsDomain:DictationDefaultsDomain key:DictationDefaultsKey] boolValue] ||
         [[preferences valueForDefaultsDomain:RemoteDictationDefaultsDomain key:RemoteDictationDefaultsKey] boolValue])) {
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedDictation" object:self];
        }
    
    checkingForWindows = NO;
    
    // Kill TouchBar Tool if it's running
    NSArray *runningProcessInstances = [allRunningProcesses containsProcessObject:BTouchBarRestartAgent];
    if (runningProcessInstances.count > 0) {
        [self killProcess:runningProcessInstances[0]];
    }
    runningProcessInstances = [allRunningProcesses containsProcessObject:BTouchBarAgent];
    if (runningProcessInstances.count > 0) {
        [self killProcess:runningProcessInstances[0]];
    }
}


// Get URL (path) to either bundle or executable of a running application
- (NSURL *)getBundleOrExecutableURL:(NSRunningApplication *)runningApp
{
    NSURL *runningAppURL = runningApp.bundleURL;
    if (!runningAppURL) {
        // If this didn't work then it's probably an app without bundle, get executable URL
        runningAppURL = runningApp.executableURL;
    }
    DDLogVerbose(@"NSRunningApplication %@ bundle or executable URL: %@", runningApp, runningAppURL);
    return runningAppURL;
}


// csops() is a private syscall whose constants live in the non-public
// <sys/codesign.h> header. We use it to fetch a process's audit token so that
// code-signature validation can be pinned to a specific process instance: the
// audit token embeds the PID generation, so a recycled PID can't satisfy it.
#ifndef CS_OPS_AUDITTOKEN
#define CS_OPS_AUDITTOKEN 16
#endif
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);


// Fallback static (on-disk) code-signature validation, used only when a live
// code object for the running process can't be obtained. This re-hashes the
// executable from disk and checks it against Apple's system software signing
// certificates.
- (BOOL)staticSignedSystemExecutable:(pid_t)runningExecutablePID
{
    NSString * executablePath = [ProcessManager getExecutablePathForPID:runningExecutablePID];
    if (executablePath) {
        NSURL * executableURL = [NSURL fileURLWithPath:executablePath isDirectory:NO];

        DDLogDebug(@"Evaluating code signature of %@", executablePath);
        
        OSStatus status;
        SecStaticCodeRef ref = NULL;
        
        // obtain the cert info from the executable
        status = SecStaticCodeCreateWithPath((__bridge CFURLRef)executableURL, kSecCSDefaultFlags, &ref);
        
        if (ref == NULL) {
            DDLogDebug(@"Couldn't obtain certificate info from executable %@", executablePath);
            return NO;
        }
        if (status != noErr) {
            DDLogDebug(@"Couldn't obtain certificate info from executable %@", executablePath);
            if (ref) {
                CFRelease(ref);
            }
            return NO;
        }
        
        SecRequirementRef req = NULL;
        NSString * reqStr;
        
        if (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_14 ) {
            // Public SHA1 fingerprint of the CA certificate
            // for macOS system software signed by Apple this is the
            // "Software Signing" certificate (use Max Inspect from App Store or similar)
            reqStr = [NSString stringWithFormat:@"%@ %@ = %@%@%@",
                      @"certificate",
                      @"leaf",
                      @"H\"EFDBC9139DD98D",
                      @"BAE5A9C7165A09",
                      @"6511B15EAEF9\""
                      ];
            // create the requirement to check against
            status = SecRequirementCreateWithString((__bridge CFStringRef)reqStr, kSecCSDefaultFlags, &req);
            
            if (status == noErr && req != NULL) {
                status = SecStaticCodeCheckValidity(ref, kSecCSCheckAllArchitectures, req);
                DDLogDebug(@"Returned from checking code signature of executable %@ with status %d", executablePath, (int)status);
            }
        }

        if (status != noErr) {
            if (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_9) {
                // Public SHA1 fingerprint of the CA cert match string
                reqStr = [NSString stringWithFormat:@"%@ %@ = %@%@%@",
                          @"certificate",
                          @"leaf",
                          @"H\"013E2787748A74",
                          @"103D62D2CDBF77",
                          @"A1345517C482\""
                ];
            } else {
                reqStr = [NSString stringWithFormat:@"%@ %@ = %@%@%@",
                          @"certificate",
                          @"leaf",
                          @"H\"2203029E85EFB1",
                          @"828B928C3B6545",
                          @"F003CC0E515C\""
                ];
            }
            
            // create the requirement to check against
            status = SecRequirementCreateWithString((__bridge CFStringRef)reqStr, kSecCSDefaultFlags, &req);
            
            if (status == noErr && req != NULL) {
                status = SecStaticCodeCheckValidity(ref, kSecCSCheckAllArchitectures, req);
                DDLogDebug(@"Returned from checking code signature of executable %@ with status %d", executablePath, (int)status);
            }
        }
        
        if (ref) {
            CFRelease(ref);
        }
        if (req) {
            CFRelease(req);
        }
            
        if (status != noErr) {
            DDLogDebug(@"Code signature suggests that %@ isn't correctly signed macOS system software.", executablePath);
            return NO;
        }

        DDLogDebug(@"Code signature of %@ was checked and it positively identifies macOS system software.", executablePath);
        
        return YES;
    } else {
        DDLogDebug(@"Couldn't determine executable path of process with PID %d.", runningExecutablePID);
        return NO;
    }
}


// Check if application is a legit Apple system executable
// Validates the running process object dynamically against the "anchor apple"
// requirement (Apple's own system software). This leverages the signature the
// kernel has already verified instead of re-hashing the executable from disk,
// and pins validation to the process's audit token (which embeds the PID
// generation) so a recycled PID can't be mistaken for the process we observed.
- (BOOL)signedSystemExecutable:(pid_t)runningExecutablePID
{
    SecCodeRef codeRef = NULL;
    OSStatus status = errSecCSNoSuchCode;

    // Prefer the audit token: the watcher only surfaces raw PIDs, so we fetch
    // the token via csops. The token embeds the PID generation, defeating the
    // race where a PID is recycled between observing and validating a process.
    audit_token_t auditToken;
    if (csops(runningExecutablePID, CS_OPS_AUDITTOKEN, &auditToken, sizeof(auditToken)) == 0) {
        NSData *tokenData = [NSData dataWithBytes:&auditToken length:sizeof(auditToken)];
        NSDictionary *attributes = @{ (__bridge id)kSecGuestAttributeAudit : tokenData };
        status = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &codeRef);
    }

    // Fall back to identifying the guest by raw PID if the audit token wasn't
    // available (accepts the small residual PID-reuse race).
    if (status != errSecSuccess || codeRef == NULL) {
        NSDictionary *attributes = @{ (__bridge id)kSecGuestAttributePid : @(runningExecutablePID) };
        status = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &codeRef);
    }

    // If no live code object could be obtained, fall back to static on-disk
    // validation so we don't regress detection.
    if (status != errSecSuccess || codeRef == NULL) {
        DDLogDebug(@"Couldn't obtain code object for process with PID %d (status %d), falling back to static validation.", runningExecutablePID, (int)status);
        if (codeRef) {
            CFRelease(codeRef);
        }
        return [self staticSignedSystemExecutable:runningExecutablePID];
    }

    // "anchor apple" designates Apple's own system software (the same guarantee
    // as the Software Signing leaf-certificate checks used by the static path).
    SecRequirementRef requirement = NULL;
    status = SecRequirementCreateWithString(CFSTR("anchor apple"), kSecCSDefaultFlags, &requirement);
    if (status == errSecSuccess && requirement != NULL) {
        status = SecCodeCheckValidity(codeRef, kSecCSDefaultFlags, requirement);
        DDLogDebug(@"Dynamically validated code signature of process with PID %d, status %d", runningExecutablePID, (int)status);
    }

    if (codeRef) {
        CFRelease(codeRef);
    }
    if (requirement) {
        CFRelease(requirement);
    }

    if (status != errSecSuccess) {
        DDLogDebug(@"Code signature suggests that process with PID %d isn't correctly signed macOS system software.", runningExecutablePID);
        return NO;
    }

    DDLogDebug(@"Code signature of process with PID %d was checked and it positively identifies macOS system software.", runningExecutablePID);
    return YES;
}


// Returns YES if a genuine Apple-signed SecurityAgent (the system's authorization
// dialog, e.g. asking for keychain/Wi-Fi credentials) is currently active/frontmost.
// Used so SEB doesn't take focus back from the system dialog, also on code paths
// where regainActiveStatus: is triggered without a workspace notification (e.g. KVO
// on SEB's isActive property or a nil sender), where the activated app isn't
// available from a notification's userInfo.
- (BOOL)genuineSecurityAgentActive
{
    NSArray<NSRunningApplication *> *securityAgents = [NSRunningApplication runningApplicationsWithBundleIdentifier:securityAgentBundleID];
    for (NSRunningApplication *securityAgent in securityAgents) {
        if (securityAgent.active && [self signedSystemExecutable:securityAgent.processIdentifier]) {
            return YES;
        }
    }
    return NO;
}


#pragma mark - Monitoring of Prohibited System Functions

// Switch off display mirroring if it isn't allowed in settings
- (void)conditionallyTerminateDisplayMirroring
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    
    BOOL allowDisplayMirroring = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDisplayMirroring"];
    
    // Also set flags for screen sharing
    allowScreenSharing = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowScreenSharing"] &&
       ![preferences secureBoolForKey:@"org_safeexambrowser_SEB_screenSharingMacEnforceBlocked"];

    // Also set flag for SIGSTOP detection
    detectSIGSTOP = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_detectStoppedProcess"];
    
    // Get list of all displays
    CGDisplayCount maxDisplays = 16;
    CGDirectDisplayID onlineDisplays[maxDisplays];
    CGDisplayCount displayCount = 0;
    CGError error = CGGetOnlineDisplayList(maxDisplays, onlineDisplays, &displayCount);
    if (error != kCGErrorSuccess) {
        DDLogError(@"CGGetOnlineDisplayList error: %@", [NSError errorWithDomain:NSOSStatusErrorDomain code:error userInfo:NULL]);
        return;
    }
    CGDirectDisplayID builtinDisplay = kCGNullDirectDisplay;
    CGDirectDisplayID mainDisplay = kCGNullDirectDisplay;
    BOOL useBuiltin = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowedDisplayBuiltin"];
    BOOL useBuiltinEnforced = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowedDisplayBuiltinEnforce"];
    BOOL useBuiltinEnforcedExceptDesktop = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowedDisplayBuiltinExceptDesktop"];
    BOOL hasBuiltinDisplay = [self.systemManager hasBuiltinDisplay];
    NSUInteger maxAllowedDisplays = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_allowedDisplaysMaxNumber"];
    DDLogInfo(@"Current Settings: Maximum allowed displays: %lu, %suse built-in display.", maxAllowedDisplays, useBuiltin ? "" : "don't ");

    for (int i = 0; i < displayCount; i++)
    {
        CGDirectDisplayID display = onlineDisplays[i];
        CGRect bounds = CGDisplayBounds(display);
        BOOL isBuiltin = CGDisplayIsBuiltin(display);
        BOOL isMain = CGDisplayIsMain(display);
        BOOL isMirrored = CGDisplayIsInMirrorSet(display);
        BOOL isHWMirrored = CGDisplayIsInHWMirrorSet(display);
        BOOL isAlwaysMirrored = CGDisplayIsAlwaysInMirrorSet(display);
        uint32_t vendorID = CGDisplayVendorNumber(display);
        NSString *displayName = [NSScreen displayNameForID:display];
        
        DDLogInfo(@"Display %@ (ID %u) from vendor %u with Resolution %f x %f\n is %sbuilt-in\n is %smain\n is %smirrored\n is %sHW mirrored\n is %salways mirrored",
                  displayName,
                  display,
                  vendorID,
                  bounds.size.width,
                  bounds.size.height,
                  isBuiltin ? "" : "not ",
                  isMain ? "" : "not ",
                  isMirrored ? "" : "not ",
                  isHWMirrored ? "" : "not ",
                  isAlwaysMirrored ? "" : "not ");
        
        if (!_isAACEnabled && !_wasAACEnabled && !allowDisplayMirroring && (isMirrored || isHWMirrored)) {
            CGDisplayConfigRef displayConfigRef;
            
            error = CGBeginDisplayConfiguration(&displayConfigRef);
            if (error != kCGErrorSuccess) {
                DDLogError(@"CGBeginDisplayConfiguration error: %@", [NSError errorWithDomain:NSOSStatusErrorDomain code:error userInfo:NULL]);
                continue;
            }
            
            error = CGConfigureDisplayMirrorOfDisplay(displayConfigRef, display, kCGNullDirectDisplay);
            if (error != kCGErrorSuccess) {
                DDLogError(@"CGConfigureDisplayMirrorOfDisplay error: %@", [NSError errorWithDomain:NSOSStatusErrorDomain code:error userInfo:NULL]);
                continue;
            }
            
            error = CGCompleteDisplayConfiguration(displayConfigRef, kCGConfigureForAppOnly);
            if (error != kCGErrorSuccess) {
                DDLogError(@"CGCompleteDisplayConfiguration error: %@", [NSError errorWithDomain:NSOSStatusErrorDomain code:error userInfo:NULL]);
                continue;
            } else {
                // Switching off mirroring worked, we can abort here
                // and wait for this method to be called again after mirroring is actually off
                return;
            }
        }
        
        // Has the display the built-in flag set?
        if (isBuiltin) {
            DDLogInfo(@"Display %@ (ID %u) is claiming to be built-in", displayName, display);
            // Check if we already found another display which claims (maybe untruthfully) to be built-in
            if (builtinDisplay != kCGNullDirectDisplay) {
                // Another display claimed to be built-in, check if this one has the Apple vendor number
                if (vendorID == 1552) {
                    // This seems to be the real built-in display, rembember it
                    DDLogInfo(@"Display %@ (ID %u) seems to be the real built-in display, as its vendor ID is 1552", displayName, display);
                    builtinDisplay = display;
                }
            } else {
                // this is the first display which claims to be built-in, so save its ID
                builtinDisplay = display;
            }
        }
    }

    NSScreen *mainScreen = nil;
    NSMutableArray *screens = [NSScreen screens].mutableCopy;	// get all available screens
    DDLogDebug(@"All available screens: %@", screens);
    
    // Check if the the built-in display should be the main display according to settings
    self.sessionState.noRequiredBuiltInScreenAvailable = NO;
    if (useBuiltin) {
        DDLogInfo(@"Use built-in option set, using display with ID %u", builtinDisplay);
        // we find the matching main screen
        for (NSUInteger i = 0; i < screens.count; i++)
        {
            NSScreen *iterScreen = screens[i];
            CGDirectDisplayID screenDisplayID = iterScreen.displayID.intValue;
            if (screenDisplayID == builtinDisplay) {
                DDLogInfo(@"Found matching screen (%@) for main display (ID %u)", iterScreen, mainDisplay);
                mainScreen = iterScreen;
                mainScreen.inactive = false;
                [screens removeObjectAtIndex:i];
            }
        }
        if (!mainScreen && ((useBuiltinEnforced && hasBuiltinDisplay) ||
                            (useBuiltinEnforced && !hasBuiltinDisplay && !useBuiltinEnforcedExceptDesktop))) {
            // A built-in display is required, but not available!
            // We still have to find a main display in case of a manual override
            // of the allowedDisplayBuiltinEnforce = true setting
            self.sessionState.noRequiredBuiltInScreenAvailable = YES;
        } else if (mainScreen && self.sessionState.builtinDisplayNotAvailableDetected == YES) {
            // Now there is again a built-in display available
            // lock screen might be closed (if no other lock reason active)
            DDLogInfo(@"Built-in display is again available, lock screen might be closed.");
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedRequiredBuiltinDisplayMissing" object:self];
        }
    }
    
    // If no main display has been identified, we take the first non-built-in
    if (!mainScreen) {
        for (NSUInteger i = 0; i < screens.count; i++)
        {
            NSScreen *iterScreen = screens[i];
            CGDirectDisplayID screenDisplayID = iterScreen.displayID.intValue;
            if (screenDisplayID != builtinDisplay) {
                DDLogInfo(@"Found matching non built-in screen (%@) for main display", iterScreen);
                mainScreen = iterScreen;
                mainScreen.inactive = false;
                [screens removeObjectAtIndex:i];
                break;
            }
        }
    }
    
    // If we still don't have a screen, then useBuiltin was false and all available screens
    // (probably only one) is built-in, we just take that screen
    if (!mainScreen && screens.count > 0) {
        mainScreen = screens[0];
        mainScreen.inactive = false;
        [screens removeObjectAtIndex:0];
    }
    
    // Flag remaining screens active or inactive
    NSUInteger displaysCounter = (mainScreen != nil);
    for (NSScreen *iterScreen in screens)
    {
        if (displaysCounter < maxAllowedDisplays) {
            iterScreen.inactive = false;
            DDLogInfo(@"Flagged screen %@ as active", iterScreen);
        } else {
            iterScreen.inactive = true;
            DDLogInfo(@"Flagged screen %@ as inactive", iterScreen);
        }
        displaysCounter++;
    }
    
    _mainScreen = mainScreen;
    // Move all browser windows to the previous main screen (if they aren't on it already)
    DDLogInfo(@"Move all browser windows to new main screen %@.", mainScreen);
    [self.browserController moveAllBrowserWindowsToScreen:mainScreen];
    
    if (self.sessionState.noRequiredBuiltInScreenAvailable) {
        [[NSNotificationCenter defaultCenter]
         postNotificationName:@"detectedRequiredBuiltinDisplayMissing" object:self];
    }
}


- (BOOL) noRequiredBuiltInScreenAvailable
{
    DDLogDebug(@"%s %d", __FUNCTION__, self.sessionState.noRequiredBuiltInScreenAvailable);
    return self.sessionState.noRequiredBuiltInScreenAvailable;
}


// Switch off Siri and dictation if not allowed in settings
- (void)conditionallyDisableSpeechInput
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    allowSiri = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowSiri"];
    allowDictation = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowDictation"];
    
    // If settings demand it, switch off dictation
    if (allowDictation !=
        ([[preferences valueForDefaultsDomain:DictationDefaultsDomain key:DictationDefaultsKey] boolValue] |
         [[preferences valueForDefaultsDomain:RemoteDictationDefaultsDomain key:RemoteDictationDefaultsKey] boolValue]))
    {
        // We set the master system setting for dictation
        // to the SEB setting value (allow/disallow)
        [preferences setValue:[NSNumber numberWithBool:allowDictation]
                       forKey:DictationDefaultsKey
            forDefaultsDomain:DictationDefaultsDomain];
        
        // If dictation isn't allowed in SEB settings, we switch off
        // remote dictation (running on Apple's servers)
        // We don't change the setting for remote dictation in case
        // SEB settings allow dictation, as the user needs to confirm
        // that audio data is sent to Apple (using system settings
        // before starting SEB)!
        if (allowDictation == NO) {
            [preferences setValue:[NSNumber numberWithBool:NO]
                           forKey:RemoteDictationDefaultsKey
                forDefaultsDomain:RemoteDictationDefaultsDomain];
        }
    }

    // If settings demand it, switch off Siri
    if (allowSiri !=
        [[preferences valueForDefaultsDomain:SiriDefaultsDomain key:SiriDefaultsKey] boolValue]) {
        [preferences setValue:[NSNumber numberWithBool:allowSiri]
                       forKey:SiriDefaultsKey
            forDefaultsDomain:SiriDefaultsDomain];
    }
}


// Disable Spotlight clipboard history when using SEB's own lockdown mode
// (non-AAC) to prevent copied content from appearing in clipboard history.
// Disabling the setting also clears any existing clipboard history.
- (void)conditionallyDisablePasteboardHistory
{
    if (!_isAACEnabled) {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        BOOL pasteboardHistoryEnabled = [[preferences valueForDefaultsDomain:PasteboardHistoryDefaultsDomain
                                                                         key:PasteboardHistoryDefaultsKey] boolValue];
        if (pasteboardHistoryEnabled) {
            DDLogInfo(@"Spotlight clipboard history is enabled, disabling it for this session");
            [preferences setValue:[NSNumber numberWithBool:NO]
                           forKey:PasteboardHistoryDefaultsKey
                forDefaultsDomain:PasteboardHistoryDefaultsDomain];
        }
    }
}


// Disable Live Activities from iPhone (displayed in the menu bar) when using
// SEB's own lockdown mode (non-AAC) to prevent information leaking from iPhone.
// ControlCenter watches this key and removes Live Activities immediately.
- (void)conditionallyDisableRemoteLiveActivities
{
    if (!_isAACEnabled) {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        BOOL remoteLiveActivitiesEnabled = [[preferences valueForDefaultsDomain:RemoteLiveActivitiesDefaultsDomain
                                                                            key:RemoteLiveActivitiesDefaultsKey] boolValue];
        if (remoteLiveActivitiesEnabled) {
            DDLogInfo(@"Live Activities from iPhone are enabled, disabling them for this session");
            [preferences setValue:[NSNumber numberWithBool:NO]
                           forKey:RemoteLiveActivitiesDefaultsKey
                forDefaultsDomain:RemoteLiveActivitiesDefaultsDomain];
        }
    }
}


- (void)disableTouchBarFeatures
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];

    // Setting "Touch bar shows = F1, F2, etc. Keys" in System Preferences / Keyboard
    [preferences setValue:TouchBarGlobalDefaultsValue
                   forKey:TouchBarGlobalDefaultsKey
        forDefaultsDomain:TouchBarDefaultsDomain];

    // Setting "Press Fn key to = Show App Controls" in System Preferences / Keyboard
    [preferences setValue:@{TouchBarGlobalDefaultsValue : TouchBarFnDefaultsValue}
                   forKey:TouchBarFnDictionaryDefaultsKey
        forDefaultsDomain:TouchBarDefaultsDomain];

    [self killTouchBarAgent];
}


- (void)killAirPlayUIAgent
{
    NSArray *runningAirPlayAgents = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.AirPlayUIAgent"];
    if (runningAirPlayAgents.count != 0) {
        for (NSRunningApplication *airPlayAgent in runningAirPlayAgents) {
            DDLogDebug(@"Terminating AirPlayUIAgent %@", airPlayAgent);
            BOOL killSuccess = [airPlayAgent kill];
            DDLogVerbose(@"Success of terminating AirPlayUIAgent: %ld", (long)killSuccess);
        }
    }
}


- (void)killTouchBarAgent
{
    NSArray *runningTouchBarAgents = [NSRunningApplication runningApplicationsWithBundleIdentifier:TouchBarAgent];
    if (runningTouchBarAgents.count != 0) {
        _touchBarDetected = YES;
        for (NSRunningApplication *touchBarAgent in runningTouchBarAgents) {
            DDLogDebug(@"Terminating TouchBarAgent %@", touchBarAgent);
            BOOL killSuccess = [touchBarAgent kill];
            DDLogVerbose(@"Success of terminating TouchBarAgent: %ld", (long)killSuccess);
        }
    }
}


- (void)killScreenCaptureAgent
{
    NSArray *allRunningProcesses = [self getProcessArray];
    NSDictionary *processDetails = nil;
    NSError *error = [self runningProcessCheckForName:screenCaptureAgent inRunningProcesses:&allRunningProcesses processDetails:&processDetails];
    if (processDetails) {
        DDLogDebug(@"Terminating %@ was %@successfull (error: %@)", processDetails, error ? @"not " : @"", error);
    }
}


// Clear Pasteboard, but save the current content in case it is a NSString
- (void)clearPasteboardSavingCurrentString
{
    [self saveCurrentPasteboardString];
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    //NSInteger changeCount = [pasteboard clearContents];
    [pasteboard clearContents];
}

- (void)saveCurrentPasteboardString
{
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    //NSArray *classes = [[NSArray alloc] initWithObjects:[NSString class], [NSAttributedString class], nil];
    NSArray *classes = [[NSArray alloc] initWithObjects:[NSString class], nil];
    NSDictionary *options = [NSDictionary dictionary];
    NSArray *copiedItems = [pasteboard readObjectsForClasses:classes options:options];
    if ((copiedItems != nil) && [copiedItems count]) {
        // if there is a NSSting in the pasteboard, save it for later use
        //[[MyGlobals sharedMyGlobals] setPasteboardString:[copiedItems objectAtIndex:0]];
        [[MyGlobals sharedMyGlobals] setValue:[copiedItems objectAtIndex:0] forKey:@"pasteboardString"];
        DDLogDebug(@"String saved from pasteboard");
    } else {
        [[MyGlobals sharedMyGlobals] setValue:@"" forKey:@"pasteboardString"];
    }
#ifdef DEBUG
    //    NSString *stringFromPasteboard = [[MyGlobals sharedMyGlobals] valueForKey:@"pasteboardString"];
    //    DDLogDebug(@"Saved string from Pasteboard: %@", stringFromPasteboard);
#endif
}


// Clear Pasteboard when quitting/restarting SEB,
// If selected in Preferences, then the current Browser Exam Key is copied to the pasteboard instead
- (void)clearPasteboardCopyingBrowserExamKey
{
    // Clear Pasteboard
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    
    // Write Browser Exam Key to clipboard if enabled in prefs
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSData *hashKey;
    NSMutableArray *pasteboardStrings = NSMutableArray.new;
    BOOL copyBrowserExamKeyToClipboard = [preferences secureBoolForKey:@"org_safeexambrowser_copyBrowserExamKeyToClipboardWhenQuitting"];
    BOOL copyConfigKeyToClipboard = [preferences secureBoolForKey:@"org_safeexambrowser_copyConfigKeyToClipboardWhenQuitting"];
    BOOL moreThanOneKey = copyBrowserExamKeyToClipboard && copyConfigKeyToClipboard;
    if (copyBrowserExamKeyToClipboard) {
        hashKey = self.browserController.browserExamKey;
        [pasteboardStrings addObject:[NSString stringWithFormat:@"%@%@", (moreThanOneKey ? @"Browser Exam Key: " : @""), [hashKey base16String]]];
    }
    if (copyConfigKeyToClipboard) {
        hashKey = self.configKey;
        [pasteboardStrings addObject:[NSString stringWithFormat:@"%@%@", (moreThanOneKey ? @"Config Key: " : @""), [hashKey base16String]]];
    }

    if (pasteboardStrings.count > 0) {
        [pasteboard writeObjects:[NSArray arrayWithObject:[pasteboardStrings componentsJoinedByString:@"\n"]]];
    }
}


#pragma mark - Checks for System Environment

// Check if running on minimal allowed macOS version or a newer version
// Returns YES if the current macOS version is allowed by the active settings (initialization may
// continue), NO if not. When not allowed, a blocking alert is presented and SEB is quit from its
// completion handler; the caller MUST abort initialization (return) so no session is started. The
// alert is asynchronous under AAC on macOS 11 (shown as a sheet), so this must not rely on it
// blocking - the return value is what stops the flow.
- (BOOL)checkMinMacOSVersion
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    enforceMinMacOSVersion = NO;
    
    // Check if running on older macOS version than the one allowed in settings
    NSUInteger currentOSMajorVersion = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSUInteger currentOSMinorVersion = NSProcessInfo.processInfo.operatingSystemVersion.minorVersion;
    NSUInteger currentOSPatchVersion = NSProcessInfo.processInfo.operatingSystemVersion.patchVersion;

    NSUInteger allowMacOSVersionMajor = SEBMinMacOSVersionSupportedMajor;
    NSUInteger allowMacOSVersionMinor = SEBMinMacOSVersionSupportedMinor;
    NSUInteger allowMacOSVersionPatch = SEBMinMacOSVersionSupportedPatch;

    if (![preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowMacOSVersionNumberCheckFull"]) {
        // Manage old check only for allowed major version
        SEBMinMacOSVersion minMacOSVersion = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_minMacOSVersion"];
        switch (minMacOSVersion) {
            case SEBMinMacOS10_14:
                allowMacOSVersionMajor = 10;
                allowMacOSVersionMinor = 14;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS10_15:
                allowMacOSVersionMajor = 10;
                allowMacOSVersionMinor = 15;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS11:
                allowMacOSVersionMajor = 11;
                allowMacOSVersionMinor = 0;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS12:
                allowMacOSVersionMajor = 12;
                allowMacOSVersionMinor = 0;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS13:
                allowMacOSVersionMajor = 13;
                allowMacOSVersionMinor = 0;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS14:
                allowMacOSVersionMajor = 14;
                allowMacOSVersionMinor = 0;
                allowMacOSVersionPatch = 0;
                break;
                
            case SEBMinMacOS15:
                allowMacOSVersionMajor = 15;
                allowMacOSVersionMinor = 0;
                allowMacOSVersionPatch = 0;
                break;
                
            default:
                break;
        }
        DDLogInfo(@"%s: Is running on macOS version with index %lu allowed?", __FUNCTION__, (unsigned long)minMacOSVersion);

    } else {
        // Full granular check for allowed major, minor and patch version
        allowMacOSVersionMajor = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_allowMacOSVersionNumberMajor"];
        allowMacOSVersionMinor = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_allowMacOSVersionNumberMinor"];
        allowMacOSVersionPatch = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_allowMacOSVersionNumberPatch"];
    }
    
    DDLogInfo(@"%s: Is running on macOS version with allow major version %lu, minor version %lu, patch version %lu allowed?", __FUNCTION__, allowMacOSVersionMajor, allowMacOSVersionMinor, allowMacOSVersionPatch);

    // Check for minimal macOS version requirements of this SEB version
    if (allowMacOSVersionMajor < SEBMinMacOSVersionSupportedMajor) {
        allowMacOSVersionMajor = SEBMinMacOSVersionSupportedMajor;
        allowMacOSVersionMinor = SEBMinMacOSVersionSupportedMinor;
        allowMacOSVersionPatch = SEBMinMacOSVersionSupportedPatch;
    } else if (allowMacOSVersionMajor == SEBMinMacOSVersionSupportedMajor) {
        if (allowMacOSVersionMinor < SEBMinMacOSVersionSupportedMinor) {
            allowMacOSVersionMinor = SEBMinMacOSVersionSupportedMinor;
            allowMacOSVersionPatch = SEBMinMacOSVersionSupportedPatch;
        } else if (allowMacOSVersionMinor == SEBMinMacOSVersionSupportedMinor && allowMacOSVersionPatch < SEBMinMacOSVersionSupportedPatch) {
            allowMacOSVersionPatch = SEBMinMacOSVersionSupportedPatch;
        }
    }

    if (currentOSMajorVersion < allowMacOSVersionMajor ||
        (currentOSMajorVersion == allowMacOSVersionMajor &&
         currentOSMinorVersion < allowMacOSVersionMinor) ||
        (currentOSMajorVersion == allowMacOSVersionMajor &&
         currentOSMinorVersion == allowMacOSVersionMinor &&
         currentOSPatchVersion < allowMacOSVersionPatch)
        )
    {
        NSString *allowedMacOSVersionMinorString = @"";
        NSString *allowedMacOSVersionPatchString = @"";
        if (allowMacOSVersionPatch > 0 || allowMacOSVersionMinor > 0) {
            allowedMacOSVersionMinorString = [NSString stringWithFormat:@".%lu", (unsigned long)allowMacOSVersionMinor];
        }
        if (allowMacOSVersionPatch > 0) {
            allowedMacOSVersionPatchString = [NSString stringWithFormat:@".%lu", (unsigned long)allowMacOSVersionPatch];
        }
        NSString *alertMessageMacOSVersion = [NSString stringWithFormat:@"%@%@%lu%@%@",
                                            SEBShortAppName,
                                            NSLocalizedString(@" settings don't allow to run on the macOS version installed on this device. Update to latest macOS version or at least macOS ", @""),
                                            (unsigned long)allowMacOSVersionMajor,
                                            allowedMacOSVersionMinorString,
                                            allowedMacOSVersionPatchString];
        DDLogError(@"%s %@", __FUNCTION__, alertMessageMacOSVersion);
        
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"Running on Current macOS Version Not Allowed!", @"")]];
        [modalAlert setInformativeText:alertMessageMacOSVersion];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^terminateSEBAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            self->enforceMinMacOSVersion = YES;
            if (self.startingUp) {
                [self requestedExit:nil]; // Quit SEB
            } else {
                [self quitSEBOrSession];
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))terminateSEBAlertOK];
        return NO;
    } else {
        DDLogInfo(@"%s: Running on current macOS version is allowed.", __FUNCTION__);
    }
    return YES;
}


// Check if the running SEB version is allowed by the current settings
// (sebAllowedVersions). Returns YES if allowed (SEB may continue starting the
// session), NO if not (the caller must abort initialization). When not allowed a
// blocking alert offering to download a required SEB version is presented and SEB
// is quit; the alert is deferred to the next run loop cycle so that an in-progress
// preferences-close / session reconfiguration has fully settled (otherwise the
// modal alert can fail to come to front and only appear on a later attempt).
- (BOOL)checkAllowedSEBVersions
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSArray<NSString *> *allowedVersions = [preferences secureStringArrayForKey:@"org_safeexambrowser_SEB_sebAllowedVersions"];

    if (allowedVersions.count == 0) {
        return YES; // No SEB version restriction specified.
    }

    NSString *version = [MyGlobals versionString];
    NSString *build = [MyGlobals buildNumber];

    SEBAllowedSEBVersions *allowedSEBVersions = [SEBAllowedSEBVersions new];
    BOOL allowed = [allowedSEBVersions allowedSEBVersion:version
                                             buildNumber:build
                                                platform:SEBAllowedVersionPlatformMac
                                         allianceEdition:NO
                                      fromVersionStrings:allowedVersions];
    if (allowed) {
        DDLogInfo(@"%s: The running SEB version (%@ build %@) is allowed by current settings.", __FUNCTION__, version, build);
        return YES;
    }

    NSString *requirement = [allowedSEBVersions requirementDescriptionForPlatform:SEBAllowedVersionPlatformMac
                                                                          appName:SEBShortAppName
                                                              fromVersionStrings:allowedVersions];
    NSString *runningInfo = [NSString stringWithFormat:NSLocalizedString(@"You are running %@ version %@ (build %@). Please download and install a required version.", @""),
                             SEBShortAppName, version, build];
    NSString *informativeText = [NSString stringWithFormat:@"%@\n\n%@", requirement, runningInfo];
    DDLogError(@"%s The running SEB version (%@ build %@) is not allowed. %@", __FUNCTION__, version, build, requirement);

    dispatch_async(dispatch_get_main_queue(), ^{
        [self presentAllowedSEBVersionsNotAllowedAlertWithInformativeText:informativeText];
    });
    return NO;
}


// Presents the "SEB Version Not Allowed!" alert and quits SEB on either button.
- (void)presentAllowedSEBVersionsNotAllowedAlertWithInformativeText:(NSString *)informativeText
{
    // Bring SEB to the front so the critical alert reliably becomes key and visible
    // (see also -presentPreferencesCorruptedError).
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];

    NSAlert *modalAlert = [self newAlert];
    [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"%@ Version Not Allowed!", @""), SEBShortAppName]];
    [modalAlert setInformativeText:informativeText];
    [modalAlert addButtonWithTitle:[NSString stringWithFormat:NSLocalizedString(@"Download %@", @""), SEBShortAppName]];
    [modalAlert addButtonWithTitle:[NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBShortAppName]];
    [modalAlert setAlertStyle:NSAlertStyleCritical];
    void (^allowedSEBVersionsAlertHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
        [self removeAlertWindow:modalAlert.window];
        if (answer == NSAlertFirstButtonReturn) {
            // Open the SEB download page in the default browser before quitting.
            [self openSEBDownloadPage];
        }
        // A disallowed version can never continue into the exam: quit SEB entirely
        // (both buttons), as required.
        [self requestedExit:nil];
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))allowedSEBVersionsAlertHandler];
}


// Open the localized SEB download page on the SEB website in the default browser.
- (void)openSEBDownloadPage
{
    NSString *language = [NSLocale preferredLanguages].firstObject;
    NSString *languageCode = (language.length >= 2) ? [[language substringToIndex:2] lowercaseString] : @"en";
    // The website provides English, German and French download pages.
    if (![@[@"en", @"de", @"fr"] containsObject:languageCode]) {
        languageCode = @"en";
    }
    NSString *urlString = [NSString stringWithFormat:SEBDownloadPageFormat, languageCode];
    NSURL *url = [NSURL URLWithString:urlString];
    DDLogInfo(@"%s Opening SEB download page %@", __FUNCTION__, urlString);
    if (url) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}


// Check if SEB is placed ("installed") in an Applications folder
- (BOOL)installedInApplicationsFolder
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *currentSEBBundlePath =[[NSBundle mainBundle] bundlePath];
    BOOL installedInApplicationsFolder = false;
    DDLogDebug(@"SEB was started up from this path: %@", currentSEBBundlePath);
    if (![self isInApplicationsFolder:currentSEBBundlePath]) {
        // Has SEB to be installed in an Applications folder?
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_forceAppFolderInstall"]) {
#ifndef DEBUG
            DDLogError(@"Current settings require SEB to be installed in an Applications folder, but it isn't! SEB will therefore quit!");
            _forceAppFolder = YES;
            [self quitSEBOrSession]; // Quit SEB or the exam session
#else
            DDLogDebug(@"Current settings require SEB to be installed in an Applications folder, but it isn't! SEB would quit if not Debug build.");
#endif
        }
    } else {
        DDLogInfo(@"SEB was started up from an Applications folder.");
        installedInApplicationsFolder = true;
    }
    return installedInApplicationsFolder;
}


- (BOOL) isInApplicationsFolder:(NSString *)path
{
    NSArray *applicationDirs;
    if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_allowUserAppFolderInstall"]) {
        // Allow also user's ~/Applications directories
        applicationDirs = NSSearchPathForDirectoriesInDomains(NSApplicationDirectory,
                                                              NSLocalDomainMask | NSUserDomainMask,
                                                              YES);
    } else {
        applicationDirs = NSSearchPathForDirectoriesInDomains(NSApplicationDirectory,
                                                              NSLocalDomainMask,
                                                              YES);
    }
    for (NSString *appDir in applicationDirs) {
        if ([path hasPrefix:appDir]) return YES;
    }
    return NO;
}


// Check for command key being held down
- (BOOL)alternateKeyCheck
{
    NSEventModifierFlags modifierFlags = [NSEvent modifierFlags];
    BOOL altKeyDown = (0 != (modifierFlags & NSEventModifierFlagOption));
    return (altKeyDown && [[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_allowPreferencesWindow"]);
}


// Check for command key being held down
- (void)appSwitcherCheck
{
    NSEventModifierFlags modifierFlags = [NSEvent modifierFlags];
    _cmdKeyDown = (0 != (modifierFlags & NSEventModifierFlagCommand));
    if (_cmdKeyDown) {
        if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_enableAppSwitcherCheck"]) {
            DDLogError(@"Command key is pressed and forbidden, SEB cannot continue");
            [self requestedExit:nil]; // Quit SEB
        } else {
            DDLogWarn(@"Command key is pressed, but not forbidden in current settings");
        }
    }
}


// Check if the Force Quit window is open
- (BOOL)forceQuitWindowCheckContinue
{
    while ([self forceQuitWindowOpen]) {
        // Show alert that the Force Quit window is open
        DDLogError(@"Force Quit window is open!");
            DDLogError(@"Show error message and ask user to close it or quit SEB.");
            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:NSLocalizedString(@"Close Force Quit Window", @"")];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"%@ cannot run when the Force Quit window or another system frontmost dialog is open. Close the window or quit %@. If the window isn't open and this alert is displayed anyways, restart your Mac.", @""), SEBShortAppName, SEBShortAppName]];
            [modalAlert setAlertStyle:NSAlertStyleCritical];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Retry", @"")];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
            NSInteger answer = [modalAlert runModal];
            [self removeAlertWindow:modalAlert.window];
            switch(answer)
            {
                case NSAlertFirstButtonReturn:
                    DDLogError(@"Force Quit window was open, user clicked retry");
                    break; // Test if window is closed now
                    
                case NSAlertSecondButtonReturn:
                {
                    // Quit SEB
                    DDLogError(@"Force Quit window was open, user decided to quit SEB.");
                    [self requestedExit:nil]; // Quit SEB
                    return NO;
                }
            }
    }
    return YES;
}


// Check if the Force Quit window is open
- (BOOL)forceQuitWindowOpen
{
    BOOL forceQuitWindowOpen = false;
    NSArray *windowList = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *windowInformation in windowList) {
        if ([[windowInformation valueForKey:@"kCGWindowOwnerName"] isEqualToString:@"loginwindow"]) {
            forceQuitWindowOpen = true;
            break;
        }
    }
    return forceQuitWindowOpen;
}


#pragma mark - System Lock Down Functionalities

static bool _systemSleeping;

// Method called by I/O Kit power management
void MySleepCallBack( void * refCon, io_service_t service, natural_t messageType, void * messageArgument )
{
    DDLogDebug(@"messageType %08lx, arg %08lx\n",
		   (long unsigned int)messageType,
		   (long unsigned int)messageArgument );
	
    switch ( messageType )
    {
			
        case kIOMessageCanSystemSleep:
            /* Idle sleep is about to kick in. This message will not be sent for forced sleep.
			 Applications have a chance to prevent sleep by calling IOCancelPowerChange.
			 Most applications should not prevent idle sleep.
			 
			 Power Management waits up to 30 seconds for you to either allow or deny idle sleep.
			 If you don't acknowledge this power change by calling either IOAllowPowerChange
			 or IOCancelPowerChange, the system will wait 30 seconds then go to sleep.
			 */
			
            // cancel idle sleep
            DDLogDebug(@"kIOMessageCanSystemSleep: IOCancelPowerChange");
            IOCancelPowerChange( root_port, (long)messageArgument );
            // uncomment to allow idle sleep
            //IOAllowPowerChange( root_port, (long)messageArgument );
            break;
			
        case kIOMessageSystemWillSleep:
            /* The system WILL go to sleep. If you do not call IOAllowPowerChange or
			 IOCancelPowerChange to acknowledge this message, sleep will be
			 delayed by 30 seconds.
			 
			 NOTE: If you call IOCancelPowerChange to deny sleep it returns kIOReturnSuccess,
			 however the system WILL still go to sleep. 
			 */
            DDLogDebug(@"kIOMessageSystemWillSleep");
            _systemSleeping = true;

			//IOCancelPowerChange( root_port, (long)messageArgument );
			//IOAllowPowerChange( root_port, (long)messageArgument );
            break;
			
        case kIOMessageSystemWillPowerOn:
            //System has started the wake up process...
            DDLogDebug(@"kIOMessageSystemWillPowerOn");
            break;
			
        case kIOMessageSystemHasPoweredOn:
            //System has finished waking up...
            DDLogDebug(@"kIOMessageSystemHasPoweredOn");
            _systemSleeping = false;
			break;
			
        default:
            break;
			
    }
}


bool insideMatrix(void){
	unsigned char mem[4] = {0,0,0,0};
	//__asm ("str mem");
	if ( (mem[0]==0x00) && (mem[1]==0x40))
		return true; //printf("INSIDE MATRIX!!\n");
	else
		return false; //printf("OUTSIDE MATRIX!!\n");
	return false;
}


// Close the About Window
- (void) closeAboutWindow {
    DDLogInfo(@"Attempting to close About SEB window %@", self.aboutWindow);
    [self.aboutWindow orderOut:self];
}


// Open background windows on all available screens to prevent Finder becoming active when clicking on the desktop background
- (void) coverScreens {
    DDLogDebug(@"%s Open background windows on all available screens", __FUNCTION__);
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    BOOL allowSwitchToThirdPartyApps = ![preferences secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"];
    NSUInteger windowLevel;
    if (!allowSwitchToThirdPartyApps) {
        windowLevel = NSMainMenuWindowLevel+2;
    } else {
        windowLevel = NSNormalWindowLevel;
    }

    // The menu bar is always hidden now (the "show menu bar" setting was removed), so the covering
    // background windows always include the menu bar area.
    BOOL excludeMenuBar = NO;

    NSArray *backgroundCoveringWindows = [self fillScreensWithCoveringWindows:coveringWindowBackground windowLevel:windowLevel excludeMenuBar:excludeMenuBar];
    if (!self.capWindows) {
        self.capWindows = [NSMutableArray arrayWithArray:backgroundCoveringWindows];	// array for storing our cap (covering) background windows
    } else {
        [self.capWindows removeAllObjects];
        [self.capWindows addObjectsFromArray:backgroundCoveringWindows];
    }
}


// Replace the background covering windows without a gap: open the new ones before closing the
// old ones. Closing first briefly exposes the desktop, which is visible as flickering in areas the
// browser window doesn't cover, e.g. the menu bar/camera housing strip on MacBooks with a notch.
- (void) recoverScreens {
    NSMutableArray *previousCapWindows = [self.capWindows mutableCopy];
    [self coverScreens];
    [self closeCoveringWindows:previousCapWindows];
}

                           
// Keys for the covering window's intended display ID (NSNumber) and global frame (NSValue/NSRect),
// stored as associated objects in -fillScreensWithCoveringWindows: and used by
// -coveringWindowDidChangeScreen: to revert unsolicited moves to another display.
static const void *SEBCoveringWindowPinnedDisplayIDKey = &SEBCoveringWindowPinnedDisplayIDKey;
static const void *SEBCoveringWindowPinnedFrameKey = &SEBCoveringWindowPinnedFrameKey;


- (NSMutableArray *) fillScreensWithCoveringWindows:(coveringWindowKind)coveringWindowKind windowLevel:(NSUInteger)windowLevel excludeMenuBar:(BOOL)excludeMenuBar {
    NSMutableArray *coveringWindows = [NSMutableArray new];	// array for storing our cap (covering)  windows
    NSArray *screens = [NSScreen screens];	// get all available screens
    NSScreen *iterScreen;

    for (iterScreen in screens)
    {
        NSDictionary *screenDeviceDescription = iterScreen.deviceDescription;
        BOOL inactive = iterScreen.inactive;
        DDLogDebug(@"Screen is %@active, device description: %@", inactive ? @"in" : @"", screenDeviceDescription);
        
        // NSRect frame = size of the current screen
        NSRect frame = [iterScreen frame];
        NSUInteger styleMask = NSWindowStyleMaskBorderless;
        NSRect rect = [NSWindow contentRectForFrameRect:frame styleMask:styleMask];
        
        // Set origin of the window rect to left bottom corner (important for non-main screens, since they have offsets)
        rect.origin.x = 0;
        rect.origin.y = 0;

        // If showing menu bar
        // On OS X >= 10.10 we exclude the menu bar on all screens from the covering windows
        // On OS X <= 10.9 we exclude the menu bar only on the screen which actually displays the menu bar
        if (excludeMenuBar && (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_10 || iterScreen == screens[0])) {
            // Reduce size of covering background windows to not cover the menu bar
            rect.size.height -= iterScreen.menuBarHeight;
        }
        DDLogDebug(@"Opening %@ covering window with frame %@ and window level %ld",
                   coveringWindowKind == coveringWindowBackground ? @"background" : @"lockdown alert",
                   (NSDictionary *)CFBridgingRelease(CGRectCreateDictionaryRepresentation(rect)), windowLevel);
        id window;
        id capview;
        NSColor *windowColor;
        switch (coveringWindowKind) {
            case coveringWindowBackground: {
                window = [[NSWindow alloc] initWithContentRect:rect styleMask:styleMask backing: NSBackingStoreBuffered defer:NO screen:iterScreen];
                capview = [[CapView alloc] initWithFrame:rect];
                windowColor = [NSColor blackColor];
                [window setAccessibilityElement:NO];
                break;
            }
                
            case coveringWindowLockdownAlert: {
                window = [[CapWindow alloc] initWithContentRect:rect styleMask:styleMask backing: NSBackingStoreBuffered defer:NO screen:iterScreen];
                capview = [[NSView alloc] initWithFrame:rect];
                windowColor = [NSColor redColor];
                break;
            }
                
            case coveringWindowModalAlert: {
                window = [[CapWindow alloc] initWithContentRect:rect styleMask:styleMask backing: NSBackingStoreBuffered defer:NO screen:iterScreen];
                capview = [[NSView alloc] initWithFrame:rect];
                windowColor = [NSColor blackColor];
                ((NSWindow *)window).alphaValue = 0.4;
                break;
            }
                
            default:
                return nil;
        }
        
        [window setReleasedWhenClosed:YES];
        [window setBackgroundColor:windowColor];
        if ([NSUserDefaults standardUserDefaults].allowWindowCapture == NO) {
            [window setSharingType: NSWindowSharingNone];  //don't allow other processes to read window contents
        }
        [window newSetLevel:windowLevel];
        // On multi-display setups with macOS "Displays have separate Spaces" enabled (and especially
        // under AAC Assessment Mode), a covering window otherwise gets bound to a single display's
        // Space. That can leave some displays uncovered — including the display SEB runs on — and, for
        // the lockdown alert, the dismiss UI stranded on an inactive Space (invisible, so the lock
        // can't be dismissed). Letting the covering windows join all Spaces keeps each one visible on
        // its own screen regardless of which Space is currently active there. This applies to all
        // covering window kinds (kiosk black background, lockdown alert, modal alert).
        ((NSWindow *)window).collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                                  NSWindowCollectionBehaviorStationary |
                                                  NSWindowCollectionBehaviorFullScreenAuxiliary;
        // Explicitly position the covering window on its screen using GLOBAL coordinates. The window
        // was created via -initWithContentRect:…screen: with a zeroed origin, relying on the old
        // behaviour of interpreting the rect relative to the given screen. On current macOS that no
        // longer reliably places the window on non-main screens — they end up at the global origin
        // (0,0), i.e. all stacked on the menu-bar display, leaving the other displays (including the
        // one SEB runs on) uncovered. Setting the frame to the screen's global frame fixes this and
        // is a no-op on the main screen / single-display setups (whose origin is already (0,0)).
        NSRect coveringFrame = iterScreen.frame;
        if (excludeMenuBar && (floor(NSAppKitVersionNumber) >= NSAppKitVersionNumber10_10 || iterScreen == screens[0])) {
            coveringFrame.size.height -= iterScreen.menuBarHeight;
        }
        [((NSWindow *)window) setFrame:coveringFrame display:NO];
        //[window orderBack:self];
        [coveringWindows addObject: window];
        NSView *superview = [window contentView];
        [superview addSubview:capview];

        // Pin the covering window to the display it was placed on, so that if the system later
        // moves it to another display (observed on multi-display setups during the kiosk-mode
        // churn — presentation-option/window-level/Spaces changes), we can move it back. Without
        // this, a background cover could drift off its screen and leave an inactive display showing
        // the desktop (the uncovered-Dell bug). The intended display ID and global frame are kept as
        // associated objects; -coveringWindowDidChangeScreen: reverts unsolicited moves.
        objc_setAssociatedObject(window, SEBCoveringWindowPinnedDisplayIDKey, iterScreen.displayID, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(window, SEBCoveringWindowPinnedFrameKey, [NSValue valueWithRect:coveringFrame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(coveringWindowDidChangeScreen:)
                                                     name:NSWindowDidChangeScreenNotification
                                                   object:window];

        //[window orderBack:self];
        CapWindowController *capWindowController = [[CapWindowController alloc] initWithWindow:window];
        //CapWindow *loadedCapWindow = capWindowController.window;
        [capWindowController showWindow:self];
        // The black kiosk background covers only need to be visible; making them key/main is
        // unnecessary and was a plausible trigger for the system relocating windows across displays
        // during startup. Order them front without taking key status. The lockdown/modal alert
        // covers host the dismiss UI and still become key/front.
        if (coveringWindowKind == coveringWindowBackground) {
            // Background covers share their window level with SEB's browser windows when switching
            // to third-party apps is allowed (NSNormalWindowLevel). Ordering them front would then
            // put them on top of an already visible browser window, which happens when the covers
            // are replaced after the main browser window was opened (e.g. -adjustScreenLocking:
            // after reconfiguring from the Settings window), leaving only black screens. So order
            // them below SEB's backmost visible window at that level, if there is one.
            NSWindow *backmostWindow = [self backmostVisibleNonCoveringWindowAtLevel:((NSWindow *)window).level];
            if (backmostWindow) {
                [window orderWindow:NSWindowBelow relativeTo:backmostWindow.windowNumber];
            } else {
                [window orderFront:self];
            }
        } else {
            [window makeKeyAndOrderFront:self];
        }
        //[window orderBack:self];
        //BOOL isWindowLoaded = capWindowController.isWindowLoaded;
#ifdef DEBUG
        //DDLogDebug(@"Loaded capWindow %@, isWindowLoaded %@", loadedCapWindow, isWindowLoaded);
#endif
    }
    return coveringWindows;
}


// Returns SEB's backmost visible window at the given window level, which isn't a covering window
// (covering windows are tagged with the pinned display ID in -fillScreensWithCoveringWindows:),
// or nil if there is none.
- (nullable NSWindow *) backmostVisibleNonCoveringWindowAtLevel:(NSWindowLevel)windowLevel
{
    NSWindow *backmostWindow = nil;
    // -orderedWindows is ordered front to back
    for (NSWindow *orderedWindow in NSApp.orderedWindows) {
        if (orderedWindow.isVisible && orderedWindow.level == windowLevel &&
            !objc_getAssociatedObject(orderedWindow, SEBCoveringWindowPinnedDisplayIDKey)) {
            backmostWindow = orderedWindow;
        }
    }
    return backmostWindow;
}


// Moves a covering window back to the display it was placed on if the system relocated it to a
// different display (see the pinning note in -fillScreensWithCoveringWindows:). Loop-safe: it only
// acts when the window actually left its pinned display, so re-pinning to the correct display is a
// no-op that posts no further relocation.
- (void) coveringWindowDidChangeScreen:(NSNotification *)notification
{
    NSWindow *window = notification.object;
    NSNumber *pinnedDisplayID = objc_getAssociatedObject(window, SEBCoveringWindowPinnedDisplayIDKey);
    NSValue *pinnedFrameValue = objc_getAssociatedObject(window, SEBCoveringWindowPinnedFrameKey);
    if (!pinnedDisplayID || !pinnedFrameValue) {
        return;
    }
    if (window.screen.displayID.unsignedIntValue != pinnedDisplayID.unsignedIntValue) {
        DDLogWarn(@"Covering window %@ was moved to screen %@ by the system, moving it back to display ID %@",
                  window, window.screen, pinnedDisplayID);
        [window setFrame:pinnedFrameValue.rectValue display:YES];
    }
}


// Cover currently intersected inactive screens and
// remove cover windows of no longer intersected screens
- (void) coverInactiveScreens:(NSArray *)inactiveScreens
{
    NSMutableArray *newCoverWindows = [NSMutableArray new];
    for (NSScreen *screen in inactiveScreens) {
        // Check if this screen is already covered
        BOOL isAlreadyCovered = false;
        NSUInteger i = 0;
        while (i < _inactiveScreenWindows.count) {
            CapWindow *coverWindow = _inactiveScreenWindows[i];
            if (coverWindow.screen == screen) {
                isAlreadyCovered = true;
                [newCoverWindows addObject:coverWindow];
                [_inactiveScreenWindows removeObject:coverWindow];
                break;
            } else {
                i++;
            }
        }
        if (!isAlreadyCovered) {
            CapWindow *newCoverWindow = [self coverInactiveScreen:screen];
            [newCoverWindows addObject:newCoverWindow];
        }
    }
    // Close covering windows if necessary
    for (CapWindow *coverWindowToClose in _inactiveScreenWindows) {
        [coverWindowToClose close];
    }
    _inactiveScreenWindows = newCoverWindows;
}


- (CapWindow *) coverInactiveScreen:(NSScreen *)screen
{
    NSRect frame = screen.frame;
    NSUInteger styleMask = NSWindowStyleMaskBorderless;
    NSRect rect = [NSWindow contentRectForFrameRect:frame styleMask:styleMask];
    
    // Set origin of the window rect to left bottom corner (important for non-main screens, since they have offsets)
    rect.origin.x = 0;
    rect.origin.y = 0;

    DDLogDebug(@"Opening inactive screen covering window with frame %@ ",
               (NSDictionary *)CFBridgingRelease(CGRectCreateDictionaryRepresentation(rect)));
    
    CapWindow *window = [[CapWindow alloc] initWithContentRect:rect styleMask:styleMask backing: NSBackingStoreBuffered defer:NO screen:screen];
    NSView *capview = [[NSView alloc] initWithFrame:rect];
    [window setReleasedWhenClosed:YES];
    [window setBackgroundColor:[NSColor orangeColor]];
    [window newSetLevel:NSScreenSaverWindowLevel];
    // Position the window on its (inactive) screen using GLOBAL coordinates and let it join all
    // Spaces, so it reliably covers that screen regardless of which display carries the menu bar or
    // which Space is active — same fix as the lockdown/background covering windows. The window was
    // created with a zeroed origin, which on current macOS no longer places it on a non-main screen.
    [window setFrame:screen.frame display:NO];
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorStationary |
                                NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSView *superview = [window contentView];
    [superview addSubview:capview];
    CapWindowController *capWindowController = [[CapWindowController alloc] initWithWindow:window];
    [capWindowController showWindow:self];
    [window makeKeyAndOrderFront:self];

    NSView *coveringView = window.contentView;
    [coveringView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [coveringView setTranslatesAutoresizingMaskIntoConstraints:YES];
    
    [coveringView addSubview:inactiveScreenCoverLabel];
    
    DDLogVerbose(@"Frame of superview: %f, %f", inactiveScreenCoverLabel.superview.frame.size.width, inactiveScreenCoverLabel.superview.frame.size.height);
    NSMutableArray *constraints = [NSMutableArray new];
    [constraints addObject:[NSLayoutConstraint constraintWithItem:inactiveScreenCoverLabel
                                                        attribute:NSLayoutAttributeCenterX
                                                        relatedBy:NSLayoutRelationEqual
                                                           toItem:inactiveScreenCoverLabel.superview
                                                        attribute:NSLayoutAttributeCenterX
                                                       multiplier:1.0
                                                         constant:0.0]];
    
    [constraints addObject:[NSLayoutConstraint constraintWithItem:inactiveScreenCoverLabel
                                                        attribute:NSLayoutAttributeCenterY
                                                        relatedBy:NSLayoutRelationEqual
                                                           toItem:inactiveScreenCoverLabel.superview
                                                        attribute:NSLayoutAttributeCenterY
                                                       multiplier:1.0
                                                         constant:0.0]];
    
    [inactiveScreenCoverLabel.superview addConstraints:constraints];

    return window;
}


// Debounces NSApplicationDidChangeScreenParametersNotification. macOS can deliver this notification
// in rapid bursts (observed every ~10 ms for over a minute while SEB sat at a permission dialog);
// running the heavy -adjustScreenLocking: for each one is wasteful and churns windows. We coalesce
// by cancelling any pending adjustment and scheduling a single one shortly after the last
// notification, so a storm collapses into one adjustment once the configuration settles. A real
// display connect/disconnect is a single notification and is handled after the short delay.
// adjustScreenLocking: is invoked with a nil argument here so the cancel below reliably matches the
// pending request (its only use of the argument is debug logging).
- (void) screenParametersChanged:(NSNotification *)notification
{
    // Ignore notifications that report an unchanged screen configuration. macOS posts
    // NSApplicationDidChangeScreenParametersNotification spuriously (notably when WebKit
    // reinitializes its GPU/display context on a page reload), and running the heavy
    // -adjustScreenLocking: for those rebuilds the covering windows (briefly exposing the desktop)
    // and resets the main browser window to its configured size. Only react when the set of
    // displays or their frames actually changed since the last adjustment; a real display
    // connect/disconnect/resolution change always alters this signature and is still handled.
    NSArray<NSString *> *currentSignature = [self currentScreenConfigurationSignature];
    if (_lastScreenConfigurationSignature && [currentSignature isEqualToArray:_lastScreenConfigurationSignature]) {
        DDLogDebug(@"%s: screen configuration unchanged (%@), ignoring spurious notification", __FUNCTION__, currentSignature);
        return;
    }
    DDLogInfo(@"%s: screen configuration changed from %@ to %@, scheduling screen locking adjustment", __FUNCTION__, _lastScreenConfigurationSignature, currentSignature);
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(adjustScreenLocking:)
                                               object:nil];
    [self performSelector:@selector(adjustScreenLocking:)
               withObject:nil
               afterDelay:0.5];
}


// A stable, comparable description of the current screen configuration: one entry per connected
// display (its display ID, frame and backing scale factor), sorted so the comparison is independent
// of enumeration order. Used by -screenParametersChanged: to detect real configuration changes.
- (NSArray<NSString *> *) currentScreenConfigurationSignature
{
    NSMutableArray<NSString *> *signature = [NSMutableArray new];
    for (NSScreen *screen in [NSScreen screens]) {
        NSRect frame = screen.frame;
        [signature addObject:[NSString stringWithFormat:@"%@:{%.0f,%.0f,%.0f,%.0f}@%.2f",
                              screen.displayID,
                              frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
                              screen.backingScaleFactor]];
    }
    [signature sortUsingSelector:@selector(compare:)];
    return signature;
}


// Called when changes of the screen configuration occur
// (new display is contected or removed or display mirroring activated)

- (void) adjustScreenLocking: (id _Nullable)sender
{
#ifdef DEBUG
    // This should only be done when the preferences window isn't open
    if (sender) {
        DDLogDebug(@"%s NSApplicationDidChangeScreenParametersNotification sender: %@", __FUNCTION__, sender);
    } else {
        DDLogDebug(@"%s", __FUNCTION__);
    }
#endif
    
    if (!_isTerminating && !self.settingsOpen) {

        // Record the screen configuration we're adjusting to, so -screenParametersChanged: can
        // ignore subsequent spurious notifications reporting this same (unchanged) configuration.
        self.lastScreenConfigurationSignature = [self currentScreenConfigurationSignature];

        // Close inactive screen covering windows if some are open
        for (CapWindow *coverWindowToClose in _inactiveScreenWindows) {
            [coverWindowToClose close];
        }
        
        // Switch off display mirroring if it isn't allowed
        [self conditionallyTerminateDisplayMirroring];
        DDLogDebug(@"Adjusting screen locking");
        
        // Check if lockdown windows are open and adjust those too
        if (self.lockdownWindows.count > 0) {
            DDLogDebug(@"Adjusting lockdown windows");
            NSDate *originalDidLockSEBTime = self.didLockSEBTime;
            // End the modal session for the covering window that's about to be closed, rebuild the
            // covering windows on the currently connected screens, then restart the modal session on
            // the new UI-hosting window. Otherwise the modal session keeps pointing at the now-closed
            // window and the rebuilt lockdown UI isn't shown / can't be used to unlock after a display
            // was connected or disconnected while SEB is locked.
            [NSApp endModalSession:lockdownModalSession];
            [self closeCoveringWindows:self.lockdownWindows];
            [self openCoveringWindows];
            NSAccessibilityPostNotification(_sebLockedViewController.view.window, NSAccessibilityFocusedWindowChangedNotification);
            lockdownModalSession = [NSApp beginModalSessionForWindow:self.lockdownWindows[0]];
            [NSApp runModalSession:lockdownModalSession];
            self.didLockSEBTime = originalDidLockSEBTime;
            DDLogDebug(@"Adjusting screen locking: didLockSEBTime %@, didBecomeActiveTime %@", self.didLockSEBTime, self.didBecomeActiveTime);
        }
        
        // Replace the covering windows (which most likely are no longer there where they should be)
        if (_isAACEnabled == NO && _wasAACEnabled == NO && !_startingUp) {

            // Open new covering background windows on all currently available screens
            // before closing the old ones, to prevent flickering
            [self recoverScreens];
        } else {
            [self closeCapWindows];
        }
        
        // We adjust position and size of the SEB Dock. In a secure session, re-pin it to the
        // main screen recomputed above (conditionallyTerminateDisplayMirroring); in client/
        // browser mode (mainScreen is nil) adjustDock re-pins it to its current screen.
        if (self.mainScreen) {
            [self.dockController moveDockToScreen:self.mainScreen];
        } else {
            [self.dockController adjustDock];
        }
        
        // We adjust the size of the main browser window
        [self.browserController adjustMainBrowserWindow];
    }
}


// Called when main browser window changed screen
- (void) changeMainScreen: (id)sender
{
    // In a secure session, the authoritative main screen decides where the dock belongs: the
    // main browser window can transiently report a wrong screen while the system moves it
    // around (it is moved back to the main screen afterwards), and following it would strand
    // the dock on a covered display. Only in client/browser mode (where mainScreen isn't
    // computed and is nil) the dock follows the main browser window.
    NSScreen *screen = self.mainScreen ?: self.browserController.mainBrowserWindow.screen;
    [self.dockController moveDockToScreen:screen];
}


- (void) closeCapWindows
{
    [self closeCoveringWindows:self.capWindows];
}


#pragma mark - Managing Modal Alerts

- (NSAlert *) newAlert
{
    NSAlert *newAlert = [[NSAlert alloc] init];
    [newAlert.window newSetLevel:NSMainMenuWindowLevel+6];
    DDLogDebug(@"Adding modal alert window %@ with level %ld", newAlert.window, newAlert.window.level);
    [_modalAlertWindows addObject:newAlert.window];
    if (self.aboutWindow.isVisible) {
        DDLogDebug(@"%s About SEB window is visible, attempting to close it.", __FUNCTION__);
        [self closeAboutWindow];
    }
    return newAlert;
}


- (void) removeAlertWindow:(NSWindow *)alertWindow
{
    if (alertWindow) {
        DDLogDebug(@"All modal alert windows %@", _modalAlertWindows);
        DDLogDebug(@"Removing modal alert window %@", alertWindow);
        [_modalAlertWindows removeObject:alertWindow];
        DDLogDebug(@"All modal alert windows after removing: %@", _modalAlertWindows);
    }
}


// Returns a visible window suitable to host a modal sheet, used on macOS 11 under AAC when no
// specific parent window is available (see -runModalAlert:conditionallyForWindow:completionHandler:).
// Prefers a full-screen cover (cap) window; otherwise any visible window (e.g. the SEB Dock).
// We deliberately do NOT create a new top-level window here: bringing up a fresh key window under
// an active AAC session on macOS 11 proved unsafe.
- (NSWindow *) anyVisibleWindowForModalHost
{
    for (NSWindow *capWindow in self.capWindows) {
        if (capWindow.isVisible) {
            return capWindow;
        }
    }
    if (NSApp.keyWindow.isVisible) {
        return NSApp.keyWindow;
    }
    if (NSApp.mainWindow.isVisible) {
        return NSApp.mainWindow;
    }
    for (NSWindow *someWindow in NSApp.windows) {
        // Skip the modal alert panels themselves; any other visible window can host the sheet.
        if (someWindow.isVisible && ![_modalAlertWindows containsObject:someWindow]) {
            return someWindow;
        }
    }
    return nil;
}

- (void) runModalAlert:(NSAlert *)alert
conditionallyForWindow:(NSWindow *)window
     completionHandler:(void (^)(NSModalResponse returnCode))handler
{
    if (@available(macOS 12.0, *)) {
    } else {
        if (@available(macOS 11.0, *)) {
            // On macOS 11 a free-standing application-modal -[NSAlert runModal] is invisible while
            // an AAC session covers the screen (it must become key/front on its own, which AAC
            // blocks). A sheet attached to a visible window IS shown and interactive under AAC, so
            // present the alert as a document-modal sheet. This is ASYNCHRONOUS: the completion
            // handler runs when the user responds and this method returns immediately. Do NOT try
            // to make it synchronous with a nested run loop - pumping the run loop under an active
            // AAC session on macOS 11 deadlocks the WindowServer (hard freeze). Callers that must
            // not proceed until the user responds (minimum-macOS-version / allowed-SEB-versions
            // checks) therefore abort their init flow when the alert is shown and act only from the
            // completion handler.
            if (_isAACEnabled || _wasAACEnabled) {
                NSWindow *hostWindow = window ?: [self anyVisibleWindowForModalHost];
                if (hostWindow) {
                    DDLogDebug(@"%s: presenting alert as async sheet on host window %@ (parent window: %@)", __FUNCTION__, hostWindow, window);
                    [alert beginSheetModalForWindow:hostWindow completionHandler:(void (^)(NSModalResponse answer))handler];
                    return;
                }
                DDLogWarn(@"%s: AAC enabled on macOS 11 but no host window available for a sheet; falling back to -runModal (visible only if no AAC session is active).", __FUNCTION__);
            }
        }
    }
    DDLogDebug(@"%s: alert window level before runModal: %ld, parent window level: %ld, elevateWindowLevels: %hhd, isAACEnabled: %hhd, wasAACEnabled: %hhd",
             __FUNCTION__,
             (long)alert.window.level,
             (long)window.level,
             [[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"],
             _isAACEnabled,
             _wasAACEnabled);
    // Center the alert on SEB's configured screen. NSAlert -runModal is application-modal and AppKit
    // centers it on the screen carrying the menu bar, which on a multi-display setup can be a display
    // SEB isn't running on. In a secure session SEB's main screen is authoritative and is where the
    // student looks, so center there — NOT on the parent window's screen: the parent passed in is
    // often the active browser window, which can be a secondary window that momentarily sits on
    // another (covered) display, dragging the alert off onto it. Only in client/pre-session mode
    // (mainScreen is nil) do we fall back to the parent window's screen. The deferred re-centering
    // wins over AppKit's own centering, which happens when the modal window is ordered front inside
    // -runModal.
    NSScreen *alertScreen = self.mainScreen ?: window.screen;
    [alert layout];
    // Ensure the alert can actually be shown on the active Space before blocking in -runModal. On
    // multi-display setups with "Displays have separate Spaces", a window bound to a single
    // display's Space can end up off-screen (not on the display's currently active Space); this
    // left startup alerts (e.g. the Location Services wait dialog) invisible while the main thread
    // sat blocked in the nested -runModal loop below, so SEB looked crashed/hung with no way to
    // dismiss the alert. Letting the alert join all Spaces (as the covering windows do) and
    // activating SEB so it becomes frontmost makes the modal reliably visible. We do NOT order the
    // alert window in ourselves here: -runModal orders and centers it, and ordering it front
    // beforehand defeated that centering.
    alert.window.collectionBehavior |= NSWindowCollectionBehaviorCanJoinAllSpaces |
                                       NSWindowCollectionBehaviorStationary |
                                       NSWindowCollectionBehaviorFullScreenAuxiliary;
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    [self centerWindow:alert.window onScreen:alertScreen];
    // -runModal re-centers the alert itself when it orders the window front, using AppKit's own
    // placement, which on a multi-display setup lands it at the wrong display's edge before our
    // deferred re-center (below) corrects it — a visible jump. Only on multi-display do we hide the
    // window until it has been re-centered and then reveal it, so the user never sees the jump. With
    // a single display AppKit's own centering is already correct, so there's nothing to correct and
    // we skip the hide/reveal to avoid a needless moment of invisibility.
    NSWindow *alertWindow = alert.window;
    BOOL multipleDisplays = NSScreen.screens.count > 1;
    if (multipleDisplays) {
        alertWindow.alphaValue = 0.0;
        // Schedule the reveal on the main run loop (common modes, which include the modal panel
        // mode -runModal runs in), NOT with dispatch_async on the main queue: callers often invoke
        // this method from inside a main-queue block (e.g. the Full Disk Access alert). The main
        // queue is serial, so a block enqueued there can't run until the enclosing block returns,
        // which only happens after -runModal ends — the alert would stay fully transparent.
        CFRunLoopRef mainRunLoop = CFRunLoopGetMain();
        CFRunLoopPerformBlock(mainRunLoop, kCFRunLoopCommonModes, ^{
            [self centerWindow:alertWindow onScreen:alertScreen];
            alertWindow.alphaValue = 1.0;
        });
        CFRunLoopWakeUp(mainRunLoop);
    }
    NSModalResponse answer = [alert runModal];
    if (handler) {
        handler(answer);
    }
}


// Center a window horizontally and vertically on the given screen's visible frame
- (void) centerWindow:(NSWindow *)windowToCenter onScreen:(NSScreen *)screen
{
    if (!windowToCenter || !screen) {
        return;
    }
    NSRect screenFrame = screen.visibleFrame;
    NSRect windowFrame = windowToCenter.frame;
    NSPoint origin = NSMakePoint(screenFrame.origin.x + (screenFrame.size.width - windowFrame.size.width) / 2,
                                 screenFrame.origin.y + (screenFrame.size.height - windowFrame.size.height) / 2);
    [windowToCenter setFrameOrigin:origin];
}


#pragma mark - Displaying Specific Alerts

- (void)presentPreferencesCorruptedError
{
    DDLogError(@"Local SEB Settings Have Been Reset");
    
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    NSAlert *modalAlert = [self newAlert];
    
    [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"Local %@ Settings Have Been Reset", @""), SEBShortAppName]];
    [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Local preferences were created by an incompatible %@ version, damaged or manipulated. They have been reset to the default settings. Ask your exam supporter to re-configure %@ correctly.", @""), SEBShortAppName, SEBShortAppName]];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
    [modalAlert setAlertStyle:NSAlertStyleCritical];
    void (^preferencesCorruptedErrorOK)(NSModalResponse) = ^void (NSModalResponse answer) {
        [self removeAlertWindow:modalAlert.window];
        DDLogInfo(@"Dismissed alert for local SEB settings have been reset");
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))preferencesCorruptedErrorOK];
}


#pragma mark - Lockdown Windows

// Handler called when SEB needs to be locked
- (void) lockSEB:(NSNotification*) notification
{
    self.didBecomeActiveTime = [NSDate date];
    DDLogDebug(@"lockSEB: %@", notification.name);
        
    dispatch_async(dispatch_get_main_queue(), ^{
        
        // Handler called when SEB resigns active state (by user switch / switch to login window)
        
        if ([[notification name] isEqualToString:
             NSWorkspaceSessionDidResignActiveNotification])
        {
            self.didResignActiveTime = [NSDate date];
            self.sessionState.userSwitchDetected = YES;
            
            // Set alert title and message strings
            [self.sebLockedViewController setLockdownAlertTitle: [NSString stringWithFormat:NSLocalizedString(@"User Switch Locked %@!", @"Lockdown alert title text for switching the user"), SEBShortAppName]
                                                        Message: [NSString stringWithFormat:NSLocalizedString(@"%@ is locked because it was attempted to switch the user. Enter the quit/unlock password, which usually exam supervision/support knows.", @"Lockdown alert message text for switching the user"), SEBShortAppName]];
            
            DDLogError(@"SessionDidResignActive: User switch / switch to login window detected!");
            [self openLockdownWindows];
            
            // Add log string for resign active
            [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"User switch / switch to login window detected", @"")] withTime:self.didResignActiveTime repeated:NO];
            
        }
        
        // Handler called when SEB becomes active again (after user switch / switch to login window)
        
        else if ([[notification name] isEqualToString:
                  NSWorkspaceSessionDidBecomeActiveNotification])
        {
            // Perform activation tasks here.
            
            DDLogError(@"SessionDidBecomeActive: Switched back after user switch / login window!");
            
            // Calculate time difference between session resigning active and becoming active again
            NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
            NSDateComponents *components = [calendar components:NSCalendarUnitMinute | NSCalendarUnitSecond
                                                       fromDate:self.didResignActiveTime
                                                         toDate:self.didBecomeActiveTime
                                                        options:NSCalendarWrapComponents];
            NSString *lockedTimeInfo = [NSString stringWithFormat:NSLocalizedString(@"%@ session was inactive for %ld:%.2ld(minutes:seconds)", @""), SEBShortAppName, components.minute, components.second];
            DDLogError(@"SessionDidBecomeActive: %@, didLockSEBTime %@, didBecomeActiveTime %@", lockedTimeInfo, self.didLockSEBTime, self.didBecomeActiveTime);
            
            // Add log string for becoming active
            [self appendErrorString:[NSString stringWithFormat:@"%@\n%@\n", NSLocalizedString(@"Switched back after user switch / login window", @""), lockedTimeInfo] withTime:self.didBecomeActiveTime repeated:NO];
            [self.sebLockedViewController.view.window makeKeyAndOrderFront:self];
        }
        
        // Handler called when attempting to re-open an exam which was interrupted before
        
        else if ([[notification name] isEqualToString:
                  @"detectedReOpeningExam"])
        {
            self.sessionState.reOpenedExamDetected = YES;
            
            [self.sebLockedViewController setLockdownAlertTitle: NSLocalizedString(@"Re-Opening Locked Exam!", @"Lockdown alert title text for re-opening a locked exam")
                                                        Message:[NSString stringWithFormat:@"%@\n\n%@",
                                                                 NSLocalizedString(@"This exam was interrupted before and not finished properly. Enter the quit/unlock password from the current session's settings, which usually exam supervision/support knows.", @""),
                                                                 [NSString stringWithFormat:NSLocalizedString(@"To avoid that %@ locks an exam, you have to always use a quit/unlock link after the exam was submitted or the quit button. Never restart your Mac while %@ is still running.", @""), SEBShortAppName, SEBShortAppName]
                                                                 ]];
            
            // Add log string for trying to re-open a locked exam
            [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Re-opening an exam which was locked before", @"")] withTime:self.didBecomeActiveTime repeated:NO];
            
            [self openLockdownWindows];
        }
        
        // Handler called when screen sharing was detected
        
        else if ([[notification name] isEqualToString:
                  @"detectedScreenSharing"])
        {
            if (!self.sessionState.screenSharingDetected) {
                self.sessionState.screenSharingDetected = YES;
                self.sebLockedViewController.overrideCheckForScreenSharing.state = NO;
                self.sebLockedViewController.overrideCheckForScreenSharing.hidden = NO;
                
                // Set custom alert message string
                [self.sebLockedViewController setLockdownAlertTitle: [NSString stringWithFormat:NSLocalizedString(@"Screen Sharing Locked %@!", @"Lockdown alert title text for screen sharing"), SEBShortAppName]
                                                            Message:[NSString stringWithFormat:@"%@\n\n%@",
                                                                     NSLocalizedString(@"Screen sharing detected. Enter the quit/unlock password, which usually exam supervision/support knows.", @""),
                                                                     [NSString stringWithFormat:NSLocalizedString(@"To avoid that %@ locks itself during an exam when it detects that screen sharing started, it's best to switch off 'Screen Sharing' and 'Remote Management' in System Preferences/Sharing and 'Back to My Mac' in System Preferences/iCloud. You can also ask your network administrators to block ports used for the VNC protocol.", @""), SEBShortAppName]
                                                                     ]];
                
                // Report screen sharing is still active every 3rd second
                self->screenSharingLogCounter = logReportCounter;
                DDLogError(@"Screen sharing was activated!");
                
                if (self.sessionState.screenSharingCheckOverride == NO) {
                    [self openLockdownWindows];
                }
                
                // Add log string for screen sharing active
                [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Screen sharing was activated", @"")] withTime:self.didBecomeActiveTime repeated:NO];
            } else {
                if (!self.lockdownWindows) {
                    self.sebLockedViewController.overrideCheckForScreenSharing.hidden = false;
                    [self openLockdownWindows];
                }
                // Add log string for screen sharing still active
                if (!self->screenSharingLogCounter--) {
                    [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Screen sharing is still active", @"")] withTime:self.didBecomeActiveTime repeated:YES];
                    self->screenSharingLogCounter = logReportCounter;
                }
            }
        }
        
        // Handler called when Siri was detected
        
        else if ([[notification name] isEqualToString:
                  @"detectedSiri"])
        {
            if (!self.sessionState.siriDetected) {
                self.sessionState.siriDetected = YES;
                self.sebLockedViewController.overrideCheckForSiri.state = NO;
                self.sebLockedViewController.overrideCheckForSiri.hidden = NO;
                
                // Set custom alert message string
                [self.sebLockedViewController setLockdownAlertTitle:[NSString stringWithFormat:NSLocalizedString(@"Siri Locked %@!", @"Lockdown alert title text for Siri"), SEBShortAppName]
                                                            Message:NSLocalizedString(@"Siri activity detected. Enter the quit/unlock password, which usually exam supervision/support knows.", @"")];
                
                // Report Siri is still active every 3rd second
                self->siriLogCounter = logReportCounter;
                DDLogError(@"Siri activity detected!");
                
                if (self.sessionState.siriCheckOverride == NO) {
                    [self openLockdownWindows];
                }
                
                // Add log string for Siri active
                [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Siri was activated", @"")] withTime:self.didBecomeActiveTime repeated:NO];
            } else {
                if (!self.lockdownWindows) {
                    self.sebLockedViewController.overrideCheckForSiri.hidden = false;
                    [self openLockdownWindows];
                }
                // Add log string for Siri still active
                if (!self->siriLogCounter--) {
                    [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Siri is still active", @"")] withTime:self.didBecomeActiveTime repeated:YES];
                    self->siriLogCounter = logReportCounter;
                }
            }
        }
        
        // Handler called when dictation was detected
        
        else if ([[notification name] isEqualToString:
                  @"detectedDictation"])
        {
            if (!self.sessionState.dictationDetected) {
                self.sessionState.dictationDetected = YES;
                self.sebLockedViewController.overrideCheckForDictation.state = NO;
                self.sebLockedViewController.overrideCheckForDictation.hidden = NO;
                
                // Set custom alert message string
                [self.sebLockedViewController setLockdownAlertTitle:[NSString stringWithFormat:NSLocalizedString(@"Dictation Locked %@!", @"Lockdown alert title text for Siri"), SEBShortAppName]
                                                            Message:NSLocalizedString(@"Dictation activity detected. Enter the quit/unlock password, which usually exam supervision/support knows.", @"")];
                
                // Report dictation is still active every 3rd second
                self->dictationLogCounter = logReportCounter;
                DDLogError(@"Dictation was activated!");
                
                if (self.sessionState.dictationCheckOverride == NO) {
                    [self openLockdownWindows];
                }
                
                // Add log string for dictation active
                [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Dictation was activated", @"")] withTime:self.didBecomeActiveTime repeated:NO];
            } else {
                if (!self.lockdownWindows) {
                    self.sebLockedViewController.overrideCheckForDictation.hidden = false;
                    [self openLockdownWindows];
                }
                // Add log string for dictation still active
                if (!self->dictationLogCounter--) {
                    [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Dictation is still active", @"")] withTime:self.didBecomeActiveTime repeated:YES];
                    self->dictationLogCounter = logReportCounter;
                }
            }
        }
        
        // Handler called when a prohibited process was detected
        
        else if ([[notification name] isEqualToString:
                  @"detectedProhibitedProcess"])
        {
            
            // Add log string for detected prohibited processes
            NSArray *allRunningProhibitedProcesses = self.runningProhibitedProcesses.copy;
            NSMutableSet *runningProhibitedProcesses = NSMutableSet.new;
            NSMutableSet *runningOverriddenProhibitedProcesses = NSMutableSet.new;
            for (NSDictionary* runningProhibitedProcess in allRunningProhibitedProcesses) {
                if ([self isOverriddenProhibitedProcess:runningProhibitedProcess]) {
                    [runningOverriddenProhibitedProcesses addObject:runningProhibitedProcess[@"name"]];
                } else {
                    [runningProhibitedProcesses addObject:runningProhibitedProcess];
                }
            }
                        
            if (!self.sessionState.processesDetected) {
                self.sessionState.processesDetected = YES;
                self.sebLockedViewController.overrideCheckForSpecifcProcesses.state = NO;
                self.sebLockedViewController.overrideCheckForSpecifcProcesses.hidden = NO;
                self.sebLockedViewController.overrideCheckForAllProcesses.state = NO;
                self.sebLockedViewController.overrideCheckForAllProcesses.hidden = NO;
                
                // Set custom alert message string
                [self.sebLockedViewController setLockdownAlertTitle:[NSString stringWithFormat:NSLocalizedString(@"Prohibited Process Locked %@!", @"Lockdown alert title text for prohibited process"), SEBShortAppName]
                                                            Message:[NSString stringWithFormat:NSLocalizedString(@"%@ is locked because a process, which isn't allowed to run cannot be terminated. Enter the quit/unlock password, which usually exam supervision/support knows.", @""), SEBShortAppName]];
                
                // Report processes are still active every 3rd second
                self->prohibitedProcessesLogCounter = logReportCounter;
                DDLogError(@"Prohibited processes detected: %@", allRunningProhibitedProcesses);
                
                if (self.sessionState.processCheckAllOverride == NO) {
                    if (self.sessionState.overriddenProhibitedProcesses.count > 0) {
                        // If checking of some processes was overriden, check if newly reported processes are overridden
                        for (NSDictionary* runningProhibitedProcess in allRunningProhibitedProcesses) {
                            if (![self isOverriddenProhibitedProcess:runningProhibitedProcess]) {
                                // Check for newly reported prohibited process was not overridden before: Open lock screen
                                DDLogDebug(@"Check for running prohibited process %@ was not overridden before", runningProhibitedProcess);
                                [self openLockdownWindows];
                                break;
                            } else {
                                DDLogDebug(@"Check for running prohibited process %@ was overridden before", runningProhibitedProcess);
                            }
                        }
                    } else {
                        // No previously overridden processes: Open lock screen
                        [self openLockdownWindows];
                    }
                }
                // Add log string for prohibited process detected
                [self appendErrorStringsFor:runningOverriddenProhibitedProcesses runningProhibitedProcesses:runningProhibitedProcesses repeated:NO];
                
            } else {
                if (!self.lockdownWindows) {
                    self.sebLockedViewController.overrideCheckForSpecifcProcesses.hidden = NO;
                    self.sebLockedViewController.overrideCheckForAllProcesses.hidden = NO;
                    [self openLockdownWindows];
                }
                
                if (!self->prohibitedProcessesLogCounter--) {
                    [self appendErrorStringsFor:runningOverriddenProhibitedProcesses runningProhibitedProcesses:runningProhibitedProcesses repeated:YES];
                    self->prohibitedProcessesLogCounter = logReportCounter;
                }
            }
        }
        
        // Handler called when a SIGSTOP was detected
        
        else if ([[notification name] isEqualToString:
                  @"detectedSIGSTOP"])
        {
#ifndef DEBUG
            
            [self.sebLockedViewController setLockdownAlertTitle: [NSString stringWithFormat:NSLocalizedString(@"%@ Process Was Stopped!", @"Lockdown alert title text for SEB process was stopped"), SEBShortAppName]
                                                        Message:[NSString stringWithFormat:NSLocalizedString(@"The %@ process was interrupted, which can indicate manipulation. Enter the quit/unlock password, which usually exam supervision/support knows.", @""), SEBShortAppName]];
            // Add log string for trying to re-open a locked exam
            // Calculate time difference between session resigning active and becoming active again
            NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
            NSDateComponents *components = [calendar components:NSCalendarUnitMinute | NSCalendarUnitSecond
                                                       fromDate:self->timeProcessCheckBeforeSIGSTOP
                                                         toDate:self.didBecomeActiveTime
                                                        options:NSCalendarWrapComponents];
            [self appendErrorString:[NSString stringWithFormat:@"%@\n", [NSString stringWithFormat:NSLocalizedString(@"%@ process was stopped for %ld:%.2ld (minutes:seconds)", @""), SEBShortAppName, components.minute, components.second]] withTime:self.didBecomeActiveTime repeated:NO];
            
            if (!self.lockdownWindows) {
                [self openLockdownWindows];
                self.didLockSEBTime = self->timeProcessCheckBeforeSIGSTOP;
            }
#endif
        }
        
        // Handler called when there is no required built-in display available
        
        else if ([[notification name] isEqualToString:
                  @"detectedRequiredBuiltinDisplayMissing"])
        {
            if (self.sessionState.builtinDisplayNotAvailableDetected == NO) {
                if (!self.settingsOpen && !self.openingSettings) {
                    // Don't display the alert or lock screen while opening new settings
                    if ((self.startingUp || self.restarting)) {
                        // SEB is starting, we give the option to quit
                        NSAlert *modalAlert = [self newAlert];
                        [modalAlert setMessageText:NSLocalizedString(@"No Built-In Display Available!", @"")];
                        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"A built-in display is required, but not available. If you're using a MacBook, use its internal display and start %@ again.", @""), SEBShortAppName]];
                        [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
                        [modalAlert setAlertStyle:NSAlertStyleCritical];
                        void (^vmDetectedHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                            [self removeAlertWindow:modalAlert.window];
                            [self quitSEBOrSession];
                        };
                        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))vmDetectedHandler];
                        return;
                    }
                    self.sessionState.builtinDisplayNotAvailableDetected = YES;
                    if (self.sessionState.builtinDisplayEnforceOverride == NO && !self.settingsOpen) {
                        self.sebLockedViewController.overrideEnforcingBuiltinScreen.state = false;
                        self.sebLockedViewController.overrideEnforcingBuiltinScreen.hidden = false;
                        [self.sebLockedViewController setLockdownAlertTitle: NSLocalizedString(@"No Built-In Display Available!", @"Lockdown alert title text for no required built-in display available")
                                                                    Message:NSLocalizedString(@"A built-in display is required, but not available. If you're using a MacBook, use its internal display. To override this requirement, select the option below and enter the quit/unlock password, which usually exam supervision/support knows.", @"")];
                    }
                    [self appendErrorString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"No built-in display available, although required in settings!", @"")] withTime:self.didBecomeActiveTime repeated:NO];
                    
                    if (self.sessionState.builtinDisplayEnforceOverride == NO) {
                        [self openLockdownWindows];
                    }
                }
            } else {
                DDLogDebug(@"%s: self.sessionState.builtinDisplayNotAvailableDetected == YES", __FUNCTION__);
                if (self.sessionState.noRequiredBuiltInScreenAvailable == NO) {
                    DDLogDebug(@"%s: self.sessionState.noRequiredBuiltInScreenAvailable == NO", __FUNCTION__);
                    // Previously there was no built-in display detected and SEB locked, now there is one available
                    // this can happen on a MacBook when the display lid was closed and now opened again
                    // if there was no previous lock message, we can close the lockdown screen
                    self.sessionState.builtinDisplayNotAvailableDetected = NO;
                    self.sebLockedViewController.overrideEnforcingBuiltinScreen.hidden = YES;
                    DDLogDebug(@"%s: _sebLockedViewController %@, quitInsteadUnlockingButton.state: %ld", __FUNCTION__, self.sebLockedViewController, (long)self.sebLockedViewController.quitInsteadUnlockingButton.state);
                    self.sebLockedViewController.quitInsteadUnlockingButton.state = NO;
                    DDLogDebug(@"%s: _sebLockedViewController.quitInsteadUnlockingButton.state: %ld", __FUNCTION__, (long)self.sebLockedViewController.quitInsteadUnlockingButton.state);
                    [self conditionallyCloseLockdownWindows];
                }
            }
        }
        
        // Handler called when dictation was detected
        
        else if ([[notification name] isEqualToString:
                  @"proctoringFailed"])
        {
            self.sessionState.proctoringFailedDetected = YES;
            // Set custom alert message string
            NSString *proctoringFailedErrorString = [notification.userInfo objectForKey:NSLocalizedFailureReasonErrorKey];
            [self.sebLockedViewController setLockdownAlertTitle:[NSString stringWithFormat:NSLocalizedString(@"Proctoring Error Locked %@!", @"Lockdown alert title text for proctoring failure"), SEBShortAppName]
                                                        Message:[NSString stringWithFormat:NSLocalizedString(@"Proctoring failed with error '%@'. Enter the quit/unlock password, which usually exam supervision/support knows.", @""), proctoringFailedErrorString]];
            self.sebLockedViewController.retryButton.hidden = NO;
            
            // Add log string for proctoring failed
            [self appendErrorString:[NSString stringWithFormat:@"%@%@\n", NSLocalizedString(@"Proctoring failed: ", @""), proctoringFailedErrorString] withTime:self.didBecomeActiveTime repeated:self.zoomUserRetryWasUsed];
            
            [self openLockdownWindows];
        } else {
            NSString *lockReason;
            BOOL isDisabled = NO;
            NSDictionary *userInfo = notification.userInfo;
            if (userInfo) {
                lockReason = [userInfo valueForKey:@"lockReason"];
                isDisabled = [[userInfo valueForKey:@"isDisabled"] boolValue];
            }
            NSString *message;
            NSString *logMessage;
            if (isDisabled) {
                message = [NSString stringWithFormat:NSLocalizedString(@"%@ is disabled. Enable %@ and restart %@.", @""), lockReason, lockReason, SEBShortAppName];
                logMessage = [NSString stringWithFormat:NSLocalizedString(@"%@ is disabled!", @""), lockReason];
            } else {
                message = [NSString stringWithFormat:@"%@", lockReason ? lockReason : NSLocalizedString(@"Please contact your exam support.", @"")];
                logMessage = lockReason;
            }
            DDLogError(@"Lock Reason: %@", lockReason);
            [self.sebLockedViewController setLockdownAlertTitle: [NSString stringWithFormat:NSLocalizedString(@"%@ is Locked!", @""), SEBShortAppName]
                                                        Message:message];
            [self appendErrorString:[NSString stringWithFormat:@"%@\n", logMessage] withTime:self.didBecomeActiveTime repeated:NO];
            [self openLockdownWindowsQuitOnly:isDisabled];
        }

    });
}


- (void) appendErrorString:(NSString *)errorString withTime:(NSDate *)errorTime repeated:(BOOL)repeated
{
    if (!repeated &&
        (_establishingSEBServerConnection || _sebServerConnectionEstablished)) {
        NSInteger notificationID = [self.serverController sendLockscreenWithMessage:[NSString stringWithFormat:@"%@", errorString]];
        NSNumber *notificationIDNumber = [NSNumber numberWithInteger:notificationID];
        [self.sebServerPendingLockscreenEvents addObject:notificationIDNumber];
    }
    [self.sebLockedViewController appendErrorString:errorString withTime:errorTime];
}


- (void)appendErrorStringsFor:(NSMutableSet *)runningOverriddenProhibitedProcesses
   runningProhibitedProcesses:(NSMutableSet *)runningProhibitedProcesses
                     repeated:(BOOL)repeated {
    if (runningProhibitedProcesses.count > 0) {
        NSArray *runningProhibitedProcessesArray = repeated ? [runningProhibitedProcesses valueForKey:@"name"] : [runningProhibitedProcesses allObjects];
        [self appendErrorString:[NSString stringWithFormat:@"%@: %@\n", NSLocalizedString(@"Prohibited processes detected", @""), runningProhibitedProcessesArray] withTime:self.didBecomeActiveTime repeated:repeated];
    }
    if (runningOverriddenProhibitedProcesses.count > 0) {
        [self appendErrorString:[NSString stringWithFormat:@"%@: %@\n", NSLocalizedString(@"Prohibited processes (check overridden) still running", @""), runningOverriddenProhibitedProcesses] withTime:self.didBecomeActiveTime repeated:repeated];
    }
}


- (NSMutableArray *) sebServerPendingLockscreenEvents
{
    if (!_sebServerPendingLockscreenEvents) {
        _sebServerPendingLockscreenEvents = [NSMutableArray new];
    }
    return _sebServerPendingLockscreenEvents;
}


- (BOOL) conditionallyLockExam:(NSString *)examURLString configKey:(NSData *)configKey
{
    if ([self.sebLockedViewController isStartingLockedExam:examURLString configKey:configKey]) {
        if ([NSUserDefaults standardUserDefaults].secureSession) {
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedReOpeningExam" object:self];
            return YES;
        } else {
            // Remove a previously locked exam
            DDLogWarn(@"Re-opening an exam which was locked before, but now doesn't have a quit password set, therefore doesn't run in secure mode.");
            [self.sebLockedViewController removeLockedExam:[[NSUserDefaults standardUserDefaults] secureStringForKey:examURLString] configKey:configKey];
        }
    }
    return NO;
}


- (void) openLockdownWindows
{
    [self openLockdownWindowsQuitOnly:NO];
}

- (void) openLockdownWindowsQuitOnly:(BOOL)quitOnly
{
    if (!self.lockdownWindows) {
        self.didLockSEBTime = [NSDate date];
        DDLogDebug(@"openLockdownWindows: didLockSEBTime %@, didBecomeActiveTime %@", self.didLockSEBTime, self.didBecomeActiveTime);

        DDLogError(@"Locking SEB with red frontmost covering windows");
        [self openCoveringWindows];
        NSAccessibilityPostNotification(_sebLockedViewController.view.window, NSAccessibilityFocusedWindowChangedNotification);
        if (quitOnly) {
            _sebLockedViewController.quitUnlockPasswordUI.hidden = YES;
            _sebLockedViewController.quitOnlyButton.hidden = NO;
        } else {
            _sebLockedViewController.quitUnlockPasswordUI.hidden = NO;
            _sebLockedViewController.quitOnlyButton.hidden = YES;
        }
        lockdownModalSession = [NSApp beginModalSessionForWindow:self.lockdownWindows[0]];
        [NSApp runModalSession:lockdownModalSession];
    }
}


- (NSData *)configKey {
    return self.browserController.configKey;
}


- (void) retryButtonPressed
{
    DDLogDebug(@"%s", __FUNCTION__);
}

- (void) successfullyRetriedToConnect
{
    self.sessionState.proctoringFailedDetected = NO;
    [self conditionallyCloseLockdownWindows];
}


- (void) correctPasswordEntered
{
#ifdef DEBUG
    DDLogInfo(@"%s, _sebLockedViewController %@", __FUNCTION__, _sebLockedViewController);
#endif
    [_sebLockedViewController shouldCloseLockdownWindows];
}


- (NSURL *) startURL
{
    return self.sessionState.startURL;
}


- (void) conditionallyCloseLockdownWindows
{
    if (_sebLockedViewController.overrideCheckForScreenSharing.hidden &&
        _sebLockedViewController.overrideEnforcingBuiltinScreen.hidden &&
        _sebLockedViewController.overrideCheckForSiri.hidden &&
        _sebLockedViewController.overrideCheckForDictation.hidden &&
        _sebLockedViewController.overrideCheckForSpecifcProcesses.hidden &&
        _sebLockedViewController.overrideCheckForAllProcesses.hidden &&
        !self.sessionState.proctoringFailedDetected &&
        !self.sessionState.userSwitchDetected) {
        DDLogDebug(@"%s: close lockdown windows", __FUNCTION__);
        [self closeLockdownWindowsAllowOverride:YES];
    }
}

- (void) closeLockdownWindowsAllowOverride:(BOOL)allowOverride
{
    if (self.lockdownWindows) {
        DDLogError(@"Unlocking SEB, removing red frontmost covering windows");

        [NSApp endModalSession:lockdownModalSession];

        if (_sebLockedViewController.overrideCheckForScreenSharing.state == YES) {
            DDLogInfo(@"%s: overrideCheckForScreenSharing selected", __FUNCTION__);
            self.sessionState.screenSharingCheckOverride = allowOverride;
            _sebLockedViewController.overrideCheckForScreenSharing.state = NO;
            _sebLockedViewController.overrideCheckForScreenSharing.hidden = YES;
        }

        if (_sebLockedViewController.overrideEnforcingBuiltinScreen.state == YES) {
            DDLogInfo(@"%s: overrideEnforcingBuiltinScreen selected", __FUNCTION__);
            if (allowOverride) {
                self.sessionState.builtinDisplayEnforceOverride = YES;
                self.sessionState.builtinDisplayNotAvailableDetected = NO;
            }
            _sebLockedViewController.overrideEnforcingBuiltinScreen.state = NO;
            _sebLockedViewController.overrideEnforcingBuiltinScreen.hidden = YES;
        }

        if (_sebLockedViewController.overrideCheckForSiri.state == YES) {
            DDLogInfo(@"%s: overrideCheckForSiri selected", __FUNCTION__);
            self.sessionState.siriCheckOverride = allowOverride;
            _sebLockedViewController.overrideCheckForSiri.state = NO;
            _sebLockedViewController.overrideCheckForSiri.hidden = YES;
        }
        
        if (_sebLockedViewController.overrideCheckForDictation.state == YES) {
            DDLogInfo(@"%s: overrideCheckForDictation selected", __FUNCTION__);
            self.sessionState.dictationCheckOverride = allowOverride;
            _sebLockedViewController.overrideCheckForDictation.state = NO;
            _sebLockedViewController.overrideCheckForDictation.hidden = YES;
        }
        
        if (_sebLockedViewController.overrideCheckForSpecifcProcesses.state == YES) {
            DDLogInfo(@"%s: overrideCheckForSpecifcProcesses selected", __FUNCTION__);
            if (allowOverride) {
                self.sessionState.processCheckSpecificOverride = YES;
                if (_runningProhibitedProcesses.count > 0) {
                    if (!self.sessionState.overriddenProhibitedProcesses) {
                        self.sessionState.overriddenProhibitedProcesses = _runningProhibitedProcesses.copy;
                    } else {
                        self.sessionState.overriddenProhibitedProcesses = [self.sessionState.overriddenProhibitedProcesses arrayByAddingObjectsFromArray:_runningProhibitedProcesses];
                    }
                    // Check if overridden processes are prohibited BSD processes from settings
                    // and remove them from the list of the periodically called process watcher checks
                    [[ProcessManager sharedProcessManager] removeOverriddenProhibitedBSDProcesses:self.sessionState.overriddenProhibitedProcesses];
                    DDLogInfo(@"%s: overrideCheckForSpecifcProcesses: %@", __FUNCTION__, self.sessionState.overriddenProhibitedProcesses);
                }
            }
            _sebLockedViewController.overrideCheckForSpecifcProcesses.state = NO;
            _sebLockedViewController.overrideCheckForSpecifcProcesses.hidden = YES;
            self.sessionState.processesDetected = NO;
        }
        
        if (_sebLockedViewController.overrideCheckForAllProcesses.state == YES) {
            DDLogInfo(@"%s: overrideCheckForAllProcesses selected", __FUNCTION__);
            self.sessionState.processCheckAllOverride = allowOverride;
            _sebLockedViewController.overrideCheckForAllProcesses.state = NO;
            _sebLockedViewController.overrideCheckForAllProcesses.hidden = YES;
        }
        
        if (self.sessionState.screenSharingCheckOverride == NO) {
            self.sessionState.screenSharingDetected = NO;
        }
        lastTimeProcessCheck = [NSDate date];
        _SIGSTOPDetected = NO;
        
        self.sessionState.proctoringFailedDetected = NO;
        _zoomUserRetryWasUsed = NO;
        self.sessionState.userSwitchDetected = NO;
        _sebLockedViewController.retryButton.hidden = YES;
        if (self.sebServerPendingLockscreenEvents.count > 0) {
            [self.serverController confirmLockscreensWithUIDs:self.sebServerPendingLockscreenEvents.copy];
            [self.sebServerPendingLockscreenEvents removeAllObjects];
        }
        
        if (allowOverride) {
            DDLogDebug(@"%s: _sebLockedViewController %@, quitInsteadUnlockingButton.state: %ld", __FUNCTION__, _sebLockedViewController, (long)_sebLockedViewController.quitInsteadUnlockingButton.state);
            if (_sebLockedViewController.quitInsteadUnlockingButton.state == YES) {
                DDLogInfo(@"%s: overrideCheckForDictation selected", __FUNCTION__);
                _sebLockedViewController.quitInsteadUnlockingButton.state = NO;
                [self quitSEBOrSession];
            }
        } else {
            _sebLockedViewController.quitInsteadUnlockingButton.state = NO;
        }

        [_sebLockedViewController.view removeFromSuperview];
        [self closeCoveringWindows:self.lockdownWindows];
        self.lockdownWindows = nil;
    } else {
        DDLogDebug(@"%s but there are no open lockdown windows anymore, returning.", __FUNCTION__);
    }
}


- (void) openCoveringWindows
{
    DDLogDebug(@"%s", __FUNCTION__);

    self.lockdownWindows = [self fillScreensWithCoveringWindows:coveringWindowLockdownAlert
                                                    windowLevel:NSScreenSaverWindowLevel
                                                 excludeMenuBar:false];
    // The lockdown alert UI (password field etc.) and the modal session use lockdownWindows[0],
    // which is created in [NSScreen screens] order (index 0 = the menu-bar display). On a
    // multi-display setup that may not be the display SEB runs on. Move the covering window that's
    // on SEB's main screen to the front so the UI appears where the exam is shown. (This relies on
    // the covering windows now being correctly positioned per-screen and joining all Spaces.)
    for (NSUInteger i = 1; i < self.lockdownWindows.count; i++) {
        NSWindow *window = self.lockdownWindows[i];
        if (self.mainScreen && NSEqualRects(window.frame, self.mainScreen.frame)) {
            [self.lockdownWindows removeObjectAtIndex:i];
            [self.lockdownWindows insertObject:window atIndex:0];
            break;
        }
    }
    NSWindow *coveringWindow = self.lockdownWindows[0];
    NSView *coveringView = coveringWindow.contentView;
    [coveringView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [coveringView setTranslatesAutoresizingMaskIntoConstraints:true];
    
    _sebLockedViewController.sebController = self;
    
    [coveringView addSubview:_sebLockedViewController.view];
    
    DDLogVerbose(@"Frame of superview: %f, %f", _sebLockedViewController.view.superview.frame.size.width, _sebLockedViewController.view.superview.frame.size.height);
    NSMutableArray *constraints = [NSMutableArray new];
    [constraints addObject:[NSLayoutConstraint constraintWithItem:_sebLockedViewController.view
                                                        attribute:NSLayoutAttributeCenterX
                                                        relatedBy:NSLayoutRelationEqual
                                                           toItem:_sebLockedViewController.view.superview
                                                        attribute:NSLayoutAttributeCenterX
                                                       multiplier:1.0
                                                         constant:0.0]];
    
    [constraints addObject:[NSLayoutConstraint constraintWithItem:_sebLockedViewController.view
                                                        attribute:NSLayoutAttributeCenterY
                                                        relatedBy:NSLayoutRelationEqual
                                                           toItem:_sebLockedViewController.view.superview
                                                        attribute:NSLayoutAttributeCenterY
                                                       multiplier:1.0
                                                         constant:0.0]];

    [_sebLockedViewController.view.superview addConstraints:constraints];
}


- (void) closeCoveringWindows:(NSMutableArray *)windows
{
    DDLogDebug(@"%s: %@", __FUNCTION__, windows);

    // Close the covering windows
	NSUInteger windowIndex;
	NSUInteger windowCount = [windows count];
    for (windowIndex = 0; windowIndex < windowCount; windowIndex++ )
    {
        NSWindow *coveringWindow = (NSWindow *)[windows objectAtIndex:windowIndex];
        // Remove the move-back guard observer registered in -fillScreensWithCoveringWindows:
        // before the window is closed (these windows are released when closed).
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:NSWindowDidChangeScreenNotification
                                                      object:coveringWindow];
        [coveringWindow close];
	}
    [windows removeAllObjects];
}


- (void) openInfoHUD:(NSString *)lockedTimeInfo
{
    informationHUDLabel.font = [NSFont boldSystemFontOfSize:[NSFont systemFontSize]];   
    informationHUDLabel.textColor = [NSColor whiteColor];
    NSMutableString *informationText = [NSMutableString stringWithString:(lockedTimeInfo)];
    
    if (self.sessionState.reOpenedExamDetected) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Previously interrupted exam was re-opened!", @"")]];
        self.sessionState.reOpenedExamDetected = NO;
    }
    
    if (self.sessionState.screenSharingCheckOverride) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Detecting screen sharing was disabled!", @"")]];
    }
    
    if (self.sessionState.siriCheckOverride) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Detecting Siri was disabled!", @"")]];
    }
    
    if (self.sessionState.dictationCheckOverride) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Detecting dictation was disabled!", @"")]];
    }
    
    if (self.sessionState.processCheckAllOverride) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Detecting processes was completely disabled!", @"")]];
    } else if (self.sessionState.processCheckSpecificOverride) {
        informationHUDLabel.textColor = [NSColor redColor];
        [informationText appendString:[NSString stringWithFormat:@"\n\n%@",
                                       NSLocalizedString(@"Detecting specific processes was disabled!", @"")]];
    }
    
    NSString *informationTextFinal = [informationText copy];
    [informationHUDLabel setStringValue:informationTextFinal];
    NSArray *screens = [NSScreen screens];    // get all available screens
    NSScreen *mainScreen = screens[0];
    
    NSPoint topLeftPoint;
    topLeftPoint.x = mainScreen.frame.origin.x + mainScreen.frame.size.width - informationHUD.frame.size.width - mainScreen.menuBarHeight;
    topLeftPoint.y = mainScreen.frame.origin.y + mainScreen.frame.size.height - 44;
    [informationHUD setFrameTopLeftPoint:topLeftPoint];
    
    informationHUD.becomesKeyOnlyIfNeeded = YES;
    // Use newSetLevel: to bypass unreliable swizzle after AAC transition
    [informationHUD newSetLevel:NSMainMenuWindowLevel+6];
    DDLogDebug(@"Opening info HUD: %@", informationTextFinal);
    [informationHUD makeKeyAndOrderFront:nil];
}


- (void) openLockModalWindows
{
    self.lockModalWindows = [self fillScreensWithCoveringWindows:coveringWindowModalAlert
                                                    windowLevel:NSScreenSaverWindowLevel
                                                 excludeMenuBar:false];
}

- (void) closeLockModalWindows
{
    [self closeCoveringWindows:self.lockModalWindows];
}


#pragma mark - Managing Other Running Applications

- (void) startTask {
	// Start third party application from within SEB
	
	// Path to Excel
	NSString *pathToTask=@"/Applications/Preview.app/Contents/MacOS/Preview";
	
	// Parameter and path to XUL-SEB Application
	NSArray *taskArguments=[NSArray arrayWithObjects:@"", nil];
	
	// Allocate and initialize a new NSTask
    NSTask *task=[[NSTask alloc] init];
	
	// Tell the NSTask what the path is to the binary it should launch
    [task setLaunchPath:pathToTask];
    
    // The argument that we pass to XULRunner (in the form of an array) is the path to the SEB-XUL-App
    [task setArguments:taskArguments];
    	
	// Launch the process asynchronously
	@try {
		[task launch];
	}
	@catch (NSException * e) {
		DDLogError(@"Error.  Make sure you have a valid path and arguments.");
		
	}
}


// hide all other applications if not in debug build setting
// Check if the app is listed in prohibited processes
- (void) regainActiveStatus: (id _Nullable)sender
{
#ifdef DEBUG
    DDLogInfo(@"%s: Notification:  %@", __FUNCTION__, [sender name]);
#endif
    
    NSDictionary *userInfo = [sender userInfo];
    NSRunningApplication *launchedApp = [userInfo objectForKey:NSWorkspaceApplicationKey];
    if (userInfo) {
#ifdef DEBUG
        DDLogInfo(@"Activated app localizedName: %@, bundle ID: %@, executableURL: %@", launchedApp.localizedName, launchedApp.bundleIdentifier, launchedApp.executableURL);
#endif
        if (systemPreferencesOpenedForScreenRecordingPermissions && [launchedApp.bundleIdentifier isEqualToString:systemPreferencesBundleID]) {
            systemPreferencesOpenedForScreenRecordingPermissions = NO;
            [NSApp abortModal];
        }
    }

    // When SecurityAgent (the system's authorization dialog) becomes active,
    // e.g. asking for credentials to access the keychain when connecting to a
    // Wi-Fi network, SEB must not take focus back, otherwise the user can't
    // interact with the system dialog. Only skip regaining active status if
    // the process genuinely is Apple-signed system software.
    // The activated app is available from a workspace notification's userInfo,
    // but this method is also called without one (e.g. from KVO on SEB's isActive
    // property or with a nil sender), so fall back to scanning for a genuine
    // active SecurityAgent.
    BOOL launchedAppIsGenuineSecurityAgent =
        [launchedApp.bundleIdentifier isEqualToString:securityAgentBundleID] &&
        [self signedSystemExecutable:launchedApp.processIdentifier];
    if (launchedAppIsGenuineSecurityAgent || [self genuineSecurityAgentActive]) {
        DDLogDebug(@"%s: Genuine Apple-signed SecurityAgent is active, not regaining active status / forcing SEB windows to the front", __FUNCTION__);
        return;
    }

    // In AAC (Automatic Assessment Configuration) mode the system enforces the
    // lockdown. SEB must not fight for focus: when it resigns active or another
    // (permitted) app becomes active, SEB should not force its windows back to
    // the front or take input focus back. Regaining active status this way is
    // only the expected behavior in SEB's classic kiosk mode.
    if (_isAACEnabled || _wasAACEnabled) {
        DDLogDebug(@"%s: AAC active, not regaining active status / forcing SEB windows to the front", __FUNCTION__);
        return;
    }

    // Load preferences from the system's user defaults database
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    BOOL allowSwitchToThirdPartyApps = ![preferences secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"];
    if (!allowSwitchToThirdPartyApps && !self.settingsOpen && !fontRegistryUIAgentRunning) {
        // if switching to ThirdPartyApps not allowed
        DDLogDebug(@"Regain active status after %@", [sender name]);
#ifndef DEBUG
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
        if (_isAACEnabled == NO && _wasAACEnabled == NO) {
            [[NSWorkspace sharedWorkspace] performSelectorOnMainThread:@selector(hideOtherApplications) withObject:NULL waitUntilDone:NO];
        }
#endif
        [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
//        [self.browserController.mainBrowserWindow makeMainWindow];
//        [self.browserController.mainBrowserWindow makeActiveAndOrderFront];
//        [self.browserController.mainBrowserWindow makeContentFirstResponder];
        DDLogDebug(@"Active window: %@", NSApp.mainWindow);
//        NSAccessibilityPostNotification(self.browserController.mainBrowserWindow, NSAccessibilityFocusedWindowChangedNotification);
        
        if (NSApp.mainWindow) {
            NSDictionary *userInfo = @{
                NSAccessibilityUIElementsKey: @[NSApp.mainWindow],
                NSAccessibilityFocusedWindowAttribute: NSApp.mainWindow
            };
            NSAccessibilityPostNotificationWithUserInfo(NSApp.mainWindow, NSAccessibilityFocusedUIElementChangedNotification, userInfo);
        }
    }
}


- (void) appLaunch: (id)sender
{
#ifdef DEBUG
    DDLogInfo(@"%s: Notification:  %@", __FUNCTION__, [sender name]);
#endif
    
    if ([[sender name] isEqualToString:@"NSWorkspaceDidLaunchApplicationNotification"]) {
        NSDictionary *userInfo = [sender userInfo];
        if (userInfo) {
            // Save the information which app was started
            launchedApplication = [userInfo objectForKey:NSWorkspaceApplicationKey];
            NSString *launchedAppBundleID = launchedApplication.bundleIdentifier;
            DDLogInfo(@"launched app localizedName: %@, bundleID: %@ executableURL: %@", [launchedApplication localizedName], launchedAppBundleID, [launchedApplication executableURL]);
        }
    }
}


- (void) spaceSwitch: (id)sender
{
#ifdef DEBUG
    DDLogInfo(@"%s: Notification:  %@", __FUNCTION__, [sender name]);
#endif
    
    NSDictionary *userInfo = [sender userInfo];
    NSRunningApplication *workspaceSwitchingApp;
    if (userInfo) {
        workspaceSwitchingApp = [userInfo objectForKey:NSWorkspaceApplicationKey];
        DDLogInfo(@"App which switched Space localized name: %@, executable URL: %@", [workspaceSwitchingApp localizedName], [workspaceSwitchingApp executableURL]);
    }
    // If an app was started since SEB was running
    if (_isAACEnabled == NO && _wasAACEnabled == NO && launchedApplication && ![launchedApplication isEqual:[NSRunningApplication currentApplication]]) {
        // Yes: We assume it's the app which switched the space and force terminate it!
        DDLogError(@"An app was started and switched the Space. SEB will force terminate it! (app localized name: %@, executable URL: %@)", [launchedApplication localizedName], [launchedApplication executableURL]);
        
        DDLogDebug(@"Reinforcing the kiosk mode was requested");
        // Switch the strict kiosk mode temporarily off
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
        [self switchKioskModeAppsAllowed:YES overrideShowMenuBar:NO];
        
        // Close the black background covering windows
        [self closeCapWindows];
        
        [self killApplication:launchedApplication];
        launchedApplication = nil;

        // Reopen the covering Windows and reset the windows elevation levels
        DDLogDebug(@"requestedReinforceKioskMode: Reopening cap windows.");
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
        if (self.browserController.mainBrowserWindow.isVisible) {
            [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
        }
        
        // Open new covering background windows on all currently available screens
        [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
        [self coverScreens];
        
        // Switch the proper kiosk mode on again
        [self setElevateWindowLevels];
        
        [self switchKioskModeAppsAllowed:_sessionState.allowSwitchToApplications overrideShowMenuBar:NO];
        
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
        [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];

        if (NSApp.mainWindow) {
            NSDictionary *userInfo = @{
                NSAccessibilityUIElementsKey: @[NSApp.mainWindow],
                NSAccessibilityFocusedWindowAttribute: NSApp.mainWindow
            };
            NSAccessibilityPostNotificationWithUserInfo(NSApp.mainWindow, NSAccessibilityFocusedUIElementChangedNotification, userInfo);
        }
    }
}


- (BOOL) killApplication:(NSRunningApplication *)application
{
    NSString *appLocalizedName = application.localizedName;
    appLocalizedName = appLocalizedName ? appLocalizedName : application.executableURL.path;
    appLocalizedName = appLocalizedName ? appLocalizedName : @"(unknown)";
    NSURL *appURL = [self getBundleOrExecutableURL:application];
    appURL = appURL ? appURL : NSURL.new;
    NSString *appBundleID = application.bundleIdentifier;
    appBundleID = appBundleID ? appBundleID : application.bundleURL.path;
    appBundleID = appBundleID ? appBundleID : @"(unknown)";
    NSDictionary *processDetails = @{
        @"name" : appLocalizedName,
        @"PID" : [NSNumber numberWithInt:application.processIdentifier],
        @"URL": appURL,
        @"bundleID" : appBundleID
    };
    if (!self.sessionState.processCheckAllOverride && ![self isOverriddenProhibitedProcess:processDetails]) {
        BOOL killSuccess = [application kill];
        if (!killSuccess) {
            DDLogError(@"Couldn't terminate app with localized name (error %ld): %@, bundle or executable URL: %@", (long)killSuccess, appLocalizedName, appURL);
            [_runningProhibitedProcesses addObject:processDetails];
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedProhibitedProcess" object:self];
        } else {
            if ([appBundleID isEqualToString:WebKitNetworkingProcessBundleID] || [appBundleID isEqualToString:UniversalControlBundleID]) {
                DDLogVerbose(@"Successfully terminated app with localized name: %@, bundle or executable URL: %@", appLocalizedName, appURL);
            } else {
                DDLogDebug(@"Successfully terminated app with localized name: %@, bundle or executable URL: %@", appLocalizedName, appURL);
            }
            if (appURL) {
                // Add the app's file URL, so we can restart it when exiting SEB
                [_terminatedProcessesExecutableURLs addObject:appURL];
            }
        }
        return killSuccess;
    } else {
        DDLogWarn(@"Didn't terminate app with localized name: %@, bundle or executable URL: %@, because a user did override it with the quit/unlock password.", appLocalizedName, appURL);
        return YES;
    }
}


- (NSError * _Nullable) killProcessWithPID:(pid_t)processPID
{
    NSString * processName = [self getProcessName:processPID];
    NSDictionary *processDetails = @{
        @"name" : processName,
        @"PID" : [NSNumber numberWithInt:processPID]
    };
    return [self killProcess:processDetails];
}


- (NSError * _Nullable) killProcess:(NSDictionary *)processDictionary
{
    NSNumber *PID = [processDictionary objectForKey:@"PID"];
    pid_t processPID = PID.intValue;
    
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:processPID];
    NSURL *appURL = processDictionary[@"URL"];
    NSMutableDictionary *processDetails = [NSMutableDictionary new];
    NSString *processName = processDictionary[@"name"];
    if (processName) {
        [processDetails setValue:processName forKey:@"name"];
    }
    if (application) {
        appURL = [self getBundleOrExecutableURL:application];
        [processDetails setValue:application.bundleIdentifier forKey:@"bundleID"];
    } else if (!appURL) {
        NSString *executablePath = [ProcessManager getExecutablePathForPID:processPID];
        if (executablePath) {
            appURL = [NSURL fileURLWithPath:executablePath isDirectory:NO];
        }
    }
    if (appURL) {
        [processDetails setValue:appURL forKey:@"URL"];
    }

    NSError *error = nil;
    if (!self.sessionState.processCheckAllOverride && ![self isOverriddenProhibitedProcess:processDetails]) {
        BOOL killSuccess = [NSRunningApplication killProcessWithPID:processPID error:&error];
        if (killSuccess) {
            DDLogDebug(@"Successfully terminated application/process: %@", processDetails);
            if (appURL) {
                [_terminatedProcessesExecutableURLs addObject:appURL];
            }
        } else {
            DDLogError(@"Couldn't terminate application/process: %@, error code: %ld", processDetails, (long)killSuccess);
            if (![_runningProhibitedProcesses containsObject:processDetails.copy]) {
                [_runningProhibitedProcesses addObject:processDetails.copy];
            }
            [[NSNotificationCenter defaultCenter]
             postNotificationName:@"detectedProhibitedProcess" object:self];
        }
    } else {
        DDLogWarn(@"Didn't terminate app with localized name '%@' or process with bundle or executable URL '%@', because a user did override it with the quit/unlock password.", application.localizedName, appURL);
    }
    return error;
}


- (BOOL) isOverriddenProhibitedProcess:(NSDictionary *)processDetails
{
    if (self.sessionState.overriddenProhibitedProcesses) {
        NSArray *filteredOverriddenProcesses = self.sessionState.overriddenProhibitedProcesses.copy;
        NSString *bundleID = processDetails[@"bundleID"];
        if (bundleID) {
            NSPredicate *processFilter = [NSPredicate predicateWithFormat:@"bundleID ==[cd] %@", bundleID];
            filteredOverriddenProcesses = [filteredOverriddenProcesses filteredArrayUsingPredicate:processFilter];
            if (filteredOverriddenProcesses.count == 0) {
                return NO;
            }
        }
        NSURL* processURL = processDetails[@"URL"];
        if (processURL) {
            NSPredicate *processFilter = [NSPredicate predicateWithFormat:@"URL ==[cd] %@", processURL];
            filteredOverriddenProcesses = [filteredOverriddenProcesses filteredArrayUsingPredicate:processFilter];
            if (filteredOverriddenProcesses.count == 0) {
                return NO;
            }
        }
        NSString *processName = processDetails[@"name"];
        NSPredicate *processFilter = [NSPredicate predicateWithFormat:@"name ==[cd] %@", processName];
        filteredOverriddenProcesses = [filteredOverriddenProcesses filteredArrayUsingPredicate:processFilter];
        if (filteredOverriddenProcesses.count != 0) {
            return YES;
        }
    }
    return NO;
}


- (void) SEBgotActive: (id)sender {
    DDLogDebug(@"SEB got active");
//    [self startKioskMode];
}


#pragma mark - Kiosk Mode

- (void) updateAACAvailablility
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    lockdownModePolicy policy = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_lockdownModePolicy"];

    if (policy == lockdownModePolicyEnforceClassic) {
        _isAACEnabled = NO;
        DDLogInfo(@"Using lockdownModePolicyEnforceClassic%@", _overrideAAC ? @" (overrideAAC)": @"");
        return;
    }

    NSUInteger currentOSMajorVersion = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSUInteger currentOSMinorVersion = NSProcessInfo.processInfo.operatingSystemVersion.minorVersion;
    NSUInteger currentOSPatchVersion = NSProcessInfo.processInfo.operatingSystemVersion.patchVersion;

    BOOL aacDnsPrePinning = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_aacDnsPrePinning"];
    // Determine on which macOS versions AAC is possible:
    BOOL aacPossible = ((currentOSMajorVersion == 10 && currentOSMinorVersion == 15 && currentOSPatchVersion >= 4) && //>= Catalina 10.15.4
    !(currentOSMajorVersion == 10 && currentOSMinorVersion == 15 && currentOSPatchVersion == 5)) || //except 10.15.5 connectivity broken
    (aacDnsPrePinning && currentOSMajorVersion == 11) || //Big Sur 11 with DNS pre-pinning
    (aacDnsPrePinning && currentOSMajorVersion == 12 && currentOSMinorVersion == 0) || //Monterey 12.0 with DNS pre-pinning
    (currentOSMajorVersion == 12 && currentOSMinorVersion >= 1) || //12.1+ without bugs
    currentOSMajorVersion > 12;

    if (policy == lockdownModePolicyEnforceAAC) {
        enforceAACUnsupportedMacOS = !aacPossible;
        if (enforceAACUnsupportedMacOS) {
            DDLogError(@"Using lockdownModePolicyEnforceAAC but running on unsupported macOS version for AAC.");
        }
        _isAACEnabled = aacPossible && !_overrideAAC;
        DDLogInfo(@"Using lockdownModePolicyEnforceAAC%@", _overrideAAC ? @", but overrideAAC is set!": @"");

    } else {
        // lockdownModePolicyAutomatic
        if (aacPossible && !_overrideAAC) {
            // Don't use AAC when screen/window capture or screen sharing is enabled
            BOOL screenCaptureEnabled = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowScreenCapture"];
            BOOL windowCaptureEnabled = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowWindowCapture"];
            BOOL screenSharingEnabled = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowScreenSharing"] &&
                ![preferences secureBoolForKey:@"org_safeexambrowser_SEB_screenSharingMacEnforceBlocked"];
            BOOL browserScreenCaptureEnabled = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserMediaCaptureScreen"];
            BOOL enableScreenProctoring = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"];
            // Screen proctoring can capture SEB's own windows under AAC (view-based capture),
            // so it no longer forces AAC off - unless its AAC capture policy is set to None.
            ScreenProctoringAACCapturePolicy spCapturePolicy = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_screenProctoringAACCapturePolicy"];
            BOOL blockAACForScreenProctoring = enableScreenProctoring && (spCapturePolicy == ScreenProctoringAACCapturePolicyNone);
            _isAACEnabled = !screenCaptureEnabled && !windowCaptureEnabled && !screenSharingEnabled && !browserScreenCaptureEnabled && !blockAACForScreenProctoring;
        } else {
            _isAACEnabled = NO;
        }
        DDLogInfo(@"Using lockdownModePolicyAutomatic: AAC %@%@", _isAACEnabled ? @"enabled": @"disabled", _overrideAAC ? @" (overrideAAC)": @"");
    }
    [ProcessManager sharedProcessManager].isAACActive = _isAACEnabled;
}


// Method which sets the setting flag for elevating window levels according to the
// setting key allowSwitchToApplications
- (void) setElevateWindowLevels
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    _sessionState.allowSwitchToApplications = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowSwitchToApplications"];
//#ifdef DEBUG
//    if (!_isAACEnabled) {
//        _sessionState.allowSwitchToApplications = YES;
//    }
//#endif
    BOOL elevate = !(_sessionState.allowSwitchToApplications || _isAACEnabled);
    DDLogDebug(@"%s: allowSwitchToApplications=%hhd, _isAACEnabled=%hhd, _wasAACEnabled=%hhd → elevateWindowLevels=%hhd, privateUserDefaults=%hhd",
             __FUNCTION__,
             _sessionState.allowSwitchToApplications,
             _isAACEnabled,
             _wasAACEnabled,
             elevate,
             NSUserDefaults.userDefaultsPrivate);
    [preferences setSecureBool:elevate forKey:@"org_safeexambrowser_elevateWindowLevels"];
}


- (void) startKioskMode {
    DDLogDebug(@"%s", __FUNCTION__);
	// Switch to kiosk mode by setting the proper presentation options
    // Load preferences from the system's user defaults database
//    [self startKioskModeThirdPartyAppsAllowed:YES];
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    BOOL allowSwitchToThirdPartyApps = ![preferences secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"];
    DDLogDebug(@"startKioskMode switchToApplications %hhd", allowSwitchToThirdPartyApps);
    [self startKioskModeThirdPartyAppsAllowed:allowSwitchToThirdPartyApps overrideShowMenuBar:NO];

}


- (void) switchKioskModeAppsAllowed:(BOOL)allowApps overrideShowMenuBar:(BOOL)overrideShowMenuBar
{
    DDLogDebug(@"%s allowApps: %hhd overrideShowMenuBar: %hhd", __FUNCTION__, allowApps, overrideShowMenuBar);
	// Switch the kiosk mode to either only browser windows or also third party apps allowed:
    // Change presentation options and windows levels without closing/reopening cap background and browser foreground windows
    [self startKioskModeThirdPartyAppsAllowed:allowApps overrideShowMenuBar:overrideShowMenuBar];
    [self changeWindowLevels:allowApps];
}


// Change window levels without closing/reopening cap background and browser foreground windows
- (void) changeWindowLevels:(BOOL)allowApps
{
    DDLogDebug(@"%s allowApps: %hhd", __FUNCTION__, allowApps);
    
    // Change window level of cap windows
    CapWindow *capWindow;
//    BOOL allowAppsUserDefaultsSetting = [[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_allowSwitchToApplications"];
    
    for (capWindow in self.capWindows) {
        if (allowApps || _isAACEnabled) {
            [capWindow newSetLevel:NSNormalWindowLevel];
            if (_sessionState.allowSwitchToApplications) {
                capWindow.collectionBehavior = NSWindowCollectionBehaviorStationary + NSWindowCollectionBehaviorFullScreenAuxiliary +NSWindowCollectionBehaviorFullScreenDisallowsTiling;
            }
        } else {
            [capWindow newSetLevel:NSMainMenuWindowLevel+2];
        }
    }
    
    // Change window level of all open browser windows
    [self.browserController browserWindowsChangeLevelAllowApps:allowApps];
    
    // Change window level of a modal window (like an alert) if one is displayed
    [self adjustModalAlertWindowLevels:_sessionState.allowSwitchToApplications];
    
    // Change window level of the about window if it is displayed
    if (self.aboutWindow.isVisible) {
        DDLogWarn(@"About window displayed");
        if (allowApps  || _isAACEnabled) {
            [self.aboutWindow newSetLevel:NSModalPanelWindowLevel-1];
        } else {
            [self.aboutWindow newSetLevel:NSMainMenuWindowLevel+5];
        }
    }
}


- (void) startKioskModeThirdPartyAppsAllowed:(BOOL)allowSwitchToThirdPartyApps overrideShowMenuBar:(BOOL)overrideShowMenuBar
{
    DDLogDebug(@"%s", __FUNCTION__);
    // Switch to kiosk mode by setting the proper presentation options
    // Load preferences from the system's user defaults database
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    // The persistent "show menu bar" setting has been removed: the menu bar is always hidden during a
    // session. It can still be shown temporarily via overrideShowMenuBar (e.g. while settings are open).
    BOOL showMenuBar = overrideShowMenuBar;
    NSApplicationPresentationOptions presentationOptions;
    
        if (allowSwitchToThirdPartyApps) {
            [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
        } else {
            [preferences setSecureBool:YES forKey:@"org_safeexambrowser_elevateWindowLevels"];
        }
        
        if (!allowSwitchToThirdPartyApps) {
            // if switching to third party apps not allowed
            presentationOptions =
            NSApplicationPresentationDisableAppleMenu +
            NSApplicationPresentationHideDock +
            (showMenuBar ? 0 : NSApplicationPresentationHideMenuBar) +
            NSApplicationPresentationDisableProcessSwitching +
            NSApplicationPresentationDisableForceQuit +
            NSApplicationPresentationDisableSessionTermination;
        } else {
            presentationOptions =
            (showMenuBar ? 0 : NSApplicationPresentationHideMenuBar) +
            NSApplicationPresentationHideDock +
            NSApplicationPresentationDisableAppleMenu +
            NSApplicationPresentationDisableForceQuit +
            NSApplicationPresentationDisableSessionTermination;
        }
    
    @try {
        [[MyGlobals sharedMyGlobals] setStartKioskChangedPresentationOptions:YES];
        
        DDLogDebug(@"NSApp setPresentationOptions: %lo", presentationOptions);
        
        [NSApp setPresentationOptions:presentationOptions];
        [[MyGlobals sharedMyGlobals] setPresentationOptions:presentationOptions];
    }
    @catch(NSException *exception) {
        DDLogError(@"Error.  Make sure you have a valid combination of presentation options.");
    }
    
        // Change window level of a modal window (like an alert) if one is displayed
        [self adjustModalAlertWindowLevels:allowSwitchToThirdPartyApps];
        
        // Change window level of the about window if it is displayed
        if (self.aboutWindow.isVisible) {
            DDLogWarn(@"About window displayed");
            if (allowSwitchToThirdPartyApps || _isAACEnabled) {
                [self.aboutWindow newSetLevel:NSModalPanelWindowLevel-1];
            } else {
                [self.aboutWindow newSetLevel:NSMainMenuWindowLevel+5];
            }
        }
    }


// Change window level of a modal window (like an alert) if one is displayed
- (void)adjustModalAlertWindowLevels:(BOOL)allowSwitchToThirdPartyApps
{
    DDLogDebug(@"%s allowSwitchToThirdPartyApps: %hhd", __FUNCTION__, allowSwitchToThirdPartyApps);

    if (_modalAlertWindows.count) {
        DDLogWarn(@"Modal window(s) displayed");
        for (NSWindow *alertWindow in _modalAlertWindows)
        {
            if (allowSwitchToThirdPartyApps || _isAACEnabled) {
                [alertWindow newSetLevel:NSModalPanelWindowLevel];
            } else {
                [alertWindow newSetLevel:NSMainMenuWindowLevel+6];
            }
        }
    }
}


// Temporarily downgrade the classic (non-AAC) kiosk mode to "allow switching to third-party apps"
// so a permission dialog (Full Disk Access / Location Services) and the System Settings pane it
// points to can be shown in the foreground. Otherwise the strict kiosk mode keeps System Settings
// hidden behind SEB's elevated cap windows and the alert itself (created at NSMainMenuWindowLevel+6),
// and SEB steals focus back (via -regainActiveStatus:) when the user clicks into System Settings.
//
// IMPORTANT: this deliberately does NOT gate on the persisted elevateWindowLevels flag — during a
// reconfigure that flag can be out of sync with the actually-applied (strict) window levels, so we
// force the relaxed state directly. The gate is only "we are in classic kiosk mode" (not AAC).
// Setting elevateWindowLevels = NO also makes -regainActiveStatus: stop pulling focus back to SEB.
// Because -changeWindowLevels: (inside -switchKioskModeAppsAllowed:) sets modal alert levels from
// _sessionState.allowSwitchToApplications (which may still be NO for the outgoing session), the
// alert window(s) are lowered explicitly afterwards so an already-shown dialog drops below/around
// System Settings. Call AFTER the alert has been created (added to _modalAlertWindows). Idempotent
// across the Full Disk Access "Retry" recursion. Balanced by -restoreKioskModeAfterPermissionDialog.
- (BOOL) relaxKioskModeForPermissionDialog
{
    if (_isAACEnabled || _wasAACEnabled) {
        return NO;
    }
    if (_relaxedKioskForPermissionDialog) {
        // Already relaxed; re-assert the low alert level in case a new alert window was added since.
        [self adjustModalAlertWindowLevels:YES];
        return YES;
    }
    DDLogInfo(@"Temporarily downgrading classic kiosk mode (allowSwitchToApplications) so a permission dialog / System Settings can be shown.");
    _relaxedKioskForPermissionDialog = YES;
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
    [self switchKioskModeAppsAllowed:YES overrideShowMenuBar:NO];
    // Force the modal alert window(s) below the (now normal-level) System Settings-reachable state:
    // -changeWindowLevels: above may have re-raised them based on the outgoing session's setting.
    [self adjustModalAlertWindowLevels:YES];
    return YES;
}

// Restore the strict classic kiosk mode after a permission dialog, if it was downgraded by
// -relaxKioskModeForPermissionDialog. -setElevateWindowLevels is called first so the restored
// mode reflects the (possibly reconfigured) current settings' allowSwitchToApplications value;
// -switchKioskModeAppsAllowed: (not -startKioskMode) is used because it also re-elevates the cap
// window levels that were lowered while relaxed.
- (void) restoreKioskModeAfterPermissionDialog
{
    if (!_relaxedKioskForPermissionDialog) {
        return;
    }
    DDLogInfo(@"Restoring classic kiosk mode after a permission dialog.");
    _relaxedKioskForPermissionDialog = NO;
    [self setElevateWindowLevels];
    [self switchKioskModeAppsAllowed:_sessionState.allowSwitchToApplications overrideShowMenuBar:NO];
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    if (self.browserController.mainBrowserWindow.isVisible) {
        [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
    }
}


- (void)requestedReinforceKioskMode:(NSNotification *)notification
{
    [self reinforceKioskMode];
}

- (void)reinforceKioskMode
{
    if (_relaxedKioskForPermissionDialog) {
        // A permission dialog (Full Disk Access / Location Services) has temporarily downgraded the
        // kiosk mode so System Settings can be reached; don't re-tighten it (and re-hide System
        // Settings) underneath the dialog. -restoreKioskModeAfterPermissionDialog will restore it.
        DDLogDebug(@"Not reinforcing kiosk mode: it is temporarily downgraded for a permission dialog.");
        return;
    }
    if (!self.settingsOpen) {
        DDLogDebug(@"Reinforcing the kiosk mode was requested");
        
        if (_isAACEnabled == NO && _wasAACEnabled == NO) {
            // Switch the strict kiosk mode temporary off
            NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
            [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
            [self switchKioskModeAppsAllowed:YES overrideShowMenuBar:NO];

            // Reopen the covering Windows and reset the windows elevation levels
            DDLogDebug(@"requestedReinforceKioskMode: Reopening cap windows.");
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
            if (self.browserController.mainBrowserWindow.isVisible) {
                [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
            }

            // Replace the black background covering windows on all currently available screens
            // (new ones are opened before the old ones are closed, to prevent flickering)
            [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
            [self recoverScreens];
            
            // Switch the proper kiosk mode on again
            [self setElevateWindowLevels];
            
            [self switchKioskModeAppsAllowed:_sessionState.allowSwitchToApplications overrideShowMenuBar:NO];
            
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
            [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
            
            if (NSApp.mainWindow) {
                NSDictionary *userInfo = @{
                    NSAccessibilityUIElementsKey: @[NSApp.mainWindow],
                    NSAccessibilityFocusedWindowAttribute: NSApp.mainWindow
                };
                NSAccessibilityPostNotificationWithUserInfo(NSApp.mainWindow, NSAccessibilityFocusedUIElementChangedNotification, userInfo);
            }
        }
        [self.browserController.mainBrowserWindow setCalculatedFrame];
    }
}


#pragma mark - Handling Additional Apps



#pragma mark - Setup Main User Interface

- (IBAction) reload:(id)sender
{
    if (!(_screenProctoringController && _screenProctoringController.sessionIsClosing)) {
        [self reloadButtonPressed];
    }
}

// Customized cut, copy, paste Menu commands

- (IBAction) copy:(id)sender
{
    if (!self.settingsOpen) {
        [self.browserController privateCopy:sender];
    } else {
        [NSApp.keyWindow.firstResponder tryToPerform:@selector(copy:) with:sender];
    }
}


- (IBAction) cut:(id)sender
{
    if (!self.settingsOpen) {
        [self.browserController privateCut:sender];
    } else {
        [NSApp.keyWindow.firstResponder tryToPerform:@selector(cut:) with:sender];
    }
}


- (IBAction) paste:(id)sender
{
    if (!self.settingsOpen) {
        [self.browserController privatePaste:sender];
    } else {
        [NSApp.keyWindow.firstResponder tryToPerform:@selector(paste:) with:sender];
    }
}


// Find the real visible frame of a screen SEB is running on
- (NSRect) visibleFrameForScreen:(NSScreen *)screen
{
    if (!screen) {
        screen = self.browserController.mainBrowserWindow.screen;
    }
    // Get frame of the usable screen (considering if menu bar is enabled)
    NSRect screenFrame = screen.usableFrame;
    // Check if SEB Dock is displayed and reduce visibleFrame accordingly
    // Also check if mainBrowserWindow exists, because when starting with a temporary
    // browser window for loading a seb(s):// link from a authenticated server, there
    // is no main browser window open yet
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if ((!self.browserController.mainBrowserWindow || screen == self.browserController.mainBrowserWindow.screen) && [preferences secureBoolForKey:@"org_safeexambrowser_SEB_showTaskBar"]) {
        double dockHeight = [preferences secureDoubleForKey:@"org_safeexambrowser_SEB_taskBarHeight"];
        screenFrame.origin.y += dockHeight;
        screenFrame.size.height -= dockHeight;
    }
    return screenFrame;
}


// Set up and display SEB Dock
- (void) openSEBDock
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    if (self.dockController) {
        [self.dockController hideDock];
        self.dockController = nil;
    }

    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_showTaskBar"]) {
        
        DDLogDebug(@"SEBController openSEBDock: dock enabled");
        // Initialize the Dock
        SEBDockController *newDockController = [[SEBDockController alloc] init];
        self.dockController = newDockController;
        
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableSebBrowser"]) {
            SEBDockItem *dockItemSEB = [[SEBDockItem alloc] initWithTitle:SEBFullAppNameClassic
                                                                 bundleID:nil
                                                         allowManualStart:NO
                                                                     icon:[NSImage imageNamed:@"AppIcon"]
                                                          highlightedIcon:[NSImage imageNamed:@"AppIcon"]
                                                                  toolTip:nil
                                                                     menu:self.browserController.openBrowserWindowsWebViewsMenu
                                                                   target:self
                                                                   action:@selector(sebButtonPressed)
                                                          secondaryAction:nil];
            NSArray *dockButtons = [self.dockController setLeftItems:[NSArray arrayWithObjects:dockItemSEB, nil]];
            [self setUpDockLeftButtons:dockButtons];
        }
        
        // Initialize center dock items (allowed third party applications)
        if (_isAACEnabled || _sessionState.allowSwitchToApplications) {
            NSMutableArray *centerDockItems = [NSMutableArray array];
            NSArray *permittedProcesses = [ProcessManager sharedProcessManager].permittedProcesses;
            DDLogDebug(@"%@%@ enabled: Check if there are permitted apps: %@", _isAACEnabled ? @"AAC" : @"", _sessionState.allowSwitchToApplications ? @"Switching to applications" : @"", permittedProcesses);
            for (NSDictionary *permittedProcess in permittedProcesses) {
                if ([permittedProcess[@"iconInTaskbar"] boolValue] == YES) {
                    NSString *appName = permittedProcess[@"title"];
                    NSString *appBundleID = permittedProcess[@"identifier"];
                    // Skip adding a dock item for additional apps that aren't installed on this Mac,
                    // otherwise pressing the item would try to open a nil application URL (crash)
                    NSURL *appURL = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:appBundleID];
                    if (appURL == nil) {
                        DDLogWarn(@"Additional app with Bundle ID %@ isn't installed on this Mac, not adding a dock item for it.", appBundleID);
                        continue;
                    }
                    if (appName.length == 0) {
                        appName = permittedProcess[@"executable"];
                    }
                    if (appName.length == 0) {
                        appName = appBundleID;
                    }
                    BOOL allowManualStart = [permittedProcess[@"allowManualStart"] boolValue];
                    NSImage *appIcon = [[NSWorkspace sharedWorkspace] iconForFile:appURL.path];

                    SEBDockItem *dockItemApp = [[SEBDockItem alloc] initWithTitle:appName
                                                                         bundleID:appBundleID
                                                                 allowManualStart:allowManualStart
                                                                             icon:appIcon
                                                                  highlightedIcon:appIcon
                                                                          toolTip:nil
                                                                             menu:nil
                                                                           target:self
                                                                           action:@selector(appButtonPressed:)
                                                                  secondaryAction:nil];
                    [centerDockItems addObject:dockItemApp];
                }
            }
            if (centerDockItems.count > 0) {
                [self.dockController setCenterItems:centerDockItems.copy];
            }
        }
        
        // Initialize right dock items (controlls and info widgets)
        NSMutableArray *rightDockItems = [NSMutableArray array];
        
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowQuit"] &&
            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_showQuitButton"]) {
            SEBDockItem *dockItemShutDown = [[SEBDockItem alloc] initWithTitle:nil
                                                                      bundleID:nil
                                                              allowManualStart:NO
                                                                          icon:[NSImage imageNamed:@"SEBShutDownIcon"]
                                                               highlightedIcon:[NSImage imageNamed:@"SEBShutDownIconHighlighted"]
                                                                       toolTip:[NSString stringWithFormat:NSLocalizedString(@"Quit %@",nil), SEBShortAppName]
                                                                          menu:nil
                                                                        target:self
                                                                        action:@selector(quitButtonPressed)
                                                               secondaryAction:nil];
            [rightDockItems addObject:dockItemShutDown];
        }
        
        // The menu bar is always hidden, so the battery status is always shown in the SEB Dock
        // (if this Mac has an internal battery).
        SEBDockItemBattery *dockItemBattery = sebDockItemBattery;

        // Only show the battery Dock item if this Mac actually has an
        // internal battery (query the hardware via the battery controller,
        // not the Dock item's own default level property).
        if ([self.batteryController batteryLevel] != -1.0) {
            [dockItemBattery setToolTip:NSLocalizedString(@"Battery Status",nil)];
            [dockItemBattery startDisplayingBattery];
            [rightDockItems addObject:dockItemBattery];
            [self startBatteryMonitoringWithDelegate:dockItemBattery];
        }

        // WiFi control - the menu bar is always hidden, so it's shown in the SEB Dock unless
        // hideWiFiControls is set
        if (![preferences secureBoolForKey:@"org_safeexambrowser_SEB_hideWiFiControls"]) {
            sebDockItemWiFi = [[SEBDockItemWiFi alloc] init];
            sebDockItemWiFi.wifiActionDelegate = self;
            [sebDockItemWiFi startDisplayingWiFi];
            [rightDockItems addObject:sebDockItemWiFi];
            [self startWiFiMonitoringWithDelegate:sebDockItemWiFi];
        }

        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"]) {
            ScreenProctoringIconInactiveState = [NSImage imageNamed:@"SEBScreenProctoringIcon_inactive"];
            if (@available(macOS 10.14, *)) {
                ScreenProctoringIconActiveState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active"];
                ScreenProctoringIconActiveWarningState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active_warning"];
                ScreenProctoringIconActiveErrorState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active_error"];
                ScreenProctoringIconInactiveErrorState = [NSImage imageNamed:@"SEBScreenProctoringIcon_inactive_error"];
            } else {
                ScreenProctoringIconActiveState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active_green"];
                ScreenProctoringIconActiveWarningState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active_warning_orange"];
                ScreenProctoringIconActiveErrorState = [NSImage imageNamed:@"SEBScreenProctoringIcon_active_error_red"];
                ScreenProctoringIconInactiveErrorState = [NSImage imageNamed:@"SEBScreenProctoringIcon_inactive_error_red"];

            }
            ScreenProctoringIconColorActiveState = [NSColor systemGreenColor];
            ScreenProctoringIconColorWarningState = [NSColor systemOrangeColor];
            ScreenProctoringIconColorErrorState = [NSColor systemRedColor];

            SEBDockItem *dockItemProctoringView = [[SEBDockItem alloc] initWithTitle:nil
                                                                            bundleID:nil
                                                                    allowManualStart:NO
                                                                          icon:ScreenProctoringIconInactiveState
                                                               highlightedIcon:ScreenProctoringIconInactiveState
                                                                       toolTip:NSLocalizedString(@"Screen Proctoring Inactive",nil)
                                                                          menu:nil
                                                                        target:self
                                                                        action:@selector(screenProctoringButtonAction)
                                                                     secondaryAction:nil];
            [rightDockItems addObject:dockItemProctoringView];
        }
        
        if (ZoomProctoringSupported && [preferences secureBoolForKey:@"org_safeexambrowser_SEB_zoomEnable"]) {
            ProctoringIconDefaultState = [NSImage imageNamed:@"SEBProctoringViewIcon"];
//            ProctoringIconDefaultState.template = YES;
            ProctoringIconAIInactiveState = [NSImage imageNamed:@"SEBProctoringViewIcon_green"];
            ProctoringIconNormalState = [NSImage imageNamed:@"SEBProctoringViewIcon_checkmark"];
            ProctoringIconColorNormalState = [NSColor systemGreenColor];
//            ProctoringBadgeNormalState = [[CIImage alloc] initWithCGImage:[UIImage imageNamed:@"SEBBadgeCheckmark"].CGImage];
            ProctoringIconWarningState = [NSImage imageNamed:@"SEBProctoringViewIcon_warning"];
            ProctoringIconColorWarningState = [NSColor systemOrangeColor];
//            ProctoringBadgeWarningState = [[CIImage alloc] initWithCGImage:[UIImage imageNamed:@"SEBBadgeWarning"].CGImage];
            ProctoringIconErrorState = [NSImage imageNamed:@"SEBProctoringViewIcon_error"];
            ProctoringIconColorErrorState = [NSColor systemRedColor];
//            ProctoringBadgeErrorState = [[CIImage alloc] initWithCGImage:[UIImage imageNamed:@"SEBBadgeError"].CGImage];

            NSUInteger remoteProctoringViewShowPolicy = [preferences secureIntegerForKey:@"org_safeexambrowser_SEB_remoteProctoringViewShow"];
            BOOL allowToggleProctoringView = (remoteProctoringViewShowPolicy == remoteProctoringViewShowAllowToHide ||
                                              remoteProctoringViewShowPolicy == remoteProctoringViewShowAllowToShow);

            SEBDockItem *dockItemProctoringView = [[SEBDockItem alloc] initWithTitle:nil
                                                                            bundleID:nil
                                                                    allowManualStart:NO
                                                                          icon:[NSImage imageNamed:@"SEBProctoringViewIcon"]
                                                               highlightedIcon:[NSImage imageNamed:@"SEBProctoringViewIcon"]
                                                                       toolTip:allowToggleProctoringView ?
                                                   NSLocalizedString(@"Toggle Proctoring View",nil) :
                                                   NSLocalizedString(@"Remote Proctoring",nil)
                                                                          menu:nil
                                                                        target:self
                                                                        action:@selector(toggleProctoringViewVisibility)
                                                                     secondaryAction:nil];
            [rightDockItems addObject:dockItemProctoringView];
        }
        
        if (([preferences secureIntegerForKey:@"org_safeexambrowser_SEB_sebMode"] == sebModeSebServer ||
            _establishingSEBServerConnection || _sebServerConnectionEstablished) &&
            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_raiseHandButtonShow"]) {
            RaisedHandIconDefaultState = [NSImage imageNamed:@"SEBRaiseHandIcon"];
            RaisedHandIconColorDefaultState = nil;
//            RaisedHandIconDefaultState.template = YES;
            if (@available(macOS 10.14, *)) {
                RaisedHandIconRaisedState = [NSImage imageNamed:@"SEBRaiseHandIcon_raised"];
                RaisedHandIconRaisedState.template = YES;
                RaisedHandIconColorRaisedState = [NSColor systemYellowColor];
            } else {
                RaisedHandIconRaisedState = [NSImage imageNamed:@"SEBRaiseHandIcon_raised_yellow"];
            }
            SEBDockItem *dockItemRaiseHand = [[SEBDockItem alloc] initWithTitle:nil
                                                                       bundleID:nil
                                                               allowManualStart:NO
                                                                          icon:[NSImage imageNamed:@"SEBRaiseHandIcon"]
                                                               highlightedIcon:[NSImage imageNamed:@"SEBRaiseHandIcon"]
                                                                       toolTip:NSLocalizedString(@"Raise Hand",nil)
                                                                          menu:nil
                                                                        target:self
                                                                         action:@selector(toggleRaiseHand)
                                                                secondaryAction:@selector(showEnterRaiseHandMessageWindow)];
            [rightDockItems addObject:dockItemRaiseHand];
        }
        
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableSebBrowser"] &&
            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_showBackToStartButton"] &&
            ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_restartExamUseStartURL"] ||
            [preferences secureStringForKey:@"org_safeexambrowser_SEB_restartExamURL"].length > 0)) {
            NSString *restartButtonToolTip = [preferences secureStringForKey:@"org_safeexambrowser_SEB_restartExamText"];
            if (restartButtonToolTip.length == 0) {
                restartButtonToolTip = NSLocalizedString(@"Back to Start",nil);
            }
            SEBDockItem *dockItemSkipBack = [[SEBDockItem alloc] initWithTitle:nil
                                                                      bundleID:nil
                                                              allowManualStart:NO
                                                                          icon:[NSImage imageNamed:@"SEBSkipBackIcon"]
                                                               highlightedIcon:[NSImage imageNamed:@"SEBSkipBackIconHighlighted"]
                                                                       toolTip:restartButtonToolTip
                                                                          menu:nil
                                                                        target:self
                                                                        action:@selector(restartButtonPressed)
                                                               secondaryAction:nil];
            [rightDockItems addObject:dockItemSkipBack];
        }
        
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_enableSebBrowser"] &&
            ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_browserWindowAllowReload"] ||
             [preferences secureBoolForKey:@"org_safeexambrowser_SEB_newBrowserWindowAllowReload"]) &&
            [preferences secureBoolForKey:@"org_safeexambrowser_SEB_showReloadButton"]) {
            SEBDockItem *dockItemReload = [[SEBDockItem alloc] initWithTitle:nil
                                                                    bundleID:nil
                                                            allowManualStart:NO
                                                                          icon:[NSImage imageNamed:@"SEBReloadIcon"]
                                                               highlightedIcon:[NSImage imageNamed:@"SEBReloadIconHighlighted"]
                                                                       toolTip:NSLocalizedString(@"Reload Current Page",nil)
                                                                          menu:nil
                                                                        target:self
                                                                        action:@selector(reloadButtonPressed)
                                                             secondaryAction:nil];
            [rightDockItems addObject:dockItemReload];
        }
        
        if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_showTime"]) {
            SEBDockItemTime *dockItemTime = sebDockItemTime;
            [dockItemTime startDisplayingTime];
            
            [rightDockItems addObject:dockItemTime];
        }
        
        // Set right dock items
        NSArray *dockButtons = [self.dockController setRightItems:rightDockItems];
        [self setUpDockRightButtons:dockButtons];
        
        // Display the dock
        [self.dockController showDockOnScreen:_mainScreen];

    } else {
        DDLogDebug(@"SEBController openSEBDock: dock disabled");
    }
}


- (void)setUpDockLeftButtons: (NSArray *)dockButtons
{
    for (SEBDockItemButton *dockButton in dockButtons) {
        if (dockButton.action == @selector(sebButtonPressed)) {
            dockButton.accessibilityTitle = [NSString stringWithFormat:NSLocalizedString(@"Activates %@ browser. Right click displays menu with open webpages.", @""), SEBShortAppName];
        }
    }
}


- (void)setUpDockRightButtons: (NSArray *)dockButtons
{
    for (SEBDockItemButton *dockButton in dockButtons) {
        if (dockButton.action == @selector(reloadButtonPressed)) {
            _dockButtonReload = dockButton;
        }
        else if (dockButton.action == @selector(screenProctoringButtonAction)) {
            _dockButtonScreenProctoring = dockButton;
            _dockButtonScreenProctoring.image.template = YES;
            _dockButtonScreenProctoring.bezelStyle = NSBezelStyleInline;
            _dockButtonScreenProctoring.bordered = NO;
        }
        else if (dockButton.action == @selector(toggleProctoringViewVisibility)) {
            _dockButtonProctoringView = dockButton;
            _dockButtonProctoringView.image.template = YES;
            _dockButtonProctoringView.bezelStyle = NSBezelStyleInline;
            _dockButtonProctoringView.bordered = NO;
        }
        else if (dockButton.action == @selector(toggleRaiseHand)) {
            _dockButtonRaiseHand = dockButton;
            _dockButtonRaiseHand.image.template = YES;
            _dockButtonRaiseHand.bezelStyle = NSBezelStyleInline;
            _dockButtonRaiseHand.bordered = NO;
        }
    }
}


- (void) sebButtonPressed
{
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    [self.browserController.mainBrowserWindow makeKeyAndOrderFront:self];
    
    if (NSApp.mainWindow) {
        NSDictionary *userInfo = @{
            NSAccessibilityUIElementsKey: @[NSApp.mainWindow],
            NSAccessibilityFocusedWindowAttribute: NSApp.mainWindow
        };
        NSAccessibilityPostNotificationWithUserInfo(NSApp.mainWindow, NSAccessibilityFocusedUIElementChangedNotification, userInfo);
    }
}


- (void) appButtonPressed:(id)sender
{
    SEBDockItemButton *appButton = (SEBDockItemButton *)sender;
    NSString *bundleID = appButton.bundleID;
    DDLogInfo(@"Dock button pressed for app: %@", bundleID);
    NSURL *appURL = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bundleID];
    NSArray<NSRunningApplication *> *applicationInstances = [NSRunningApplication runningApplicationsWithBundleIdentifier: bundleID];
    if (applicationInstances.count == 1) {
        DDLogInfo(@"Application with Bundle ID %@ (%@) was already running", bundleID, applicationInstances[0]);
        BOOL activationSuccess = [applicationInstances[0] activateWithOptions:NSApplicationActivateAllWindows];
        DDLogInfo(@"Activating application %@ was %@successful", applicationInstances[0], activationSuccess ? @"" : @"not ");
    } else if (appURL == nil) {
        // The additional app isn't installed on this Mac: we cannot start it
        DDLogError(@"Application with Bundle ID %@ couldn't be found on this Mac and cannot be started.", bundleID);
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"Additional App Not Found", @"")];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"The additional application with the bundle identifier %@ required by the current settings isn't installed on this Mac. Ask your exam support how to proceed.", @""), bundleID]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:^(NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
        }];
    } else {
        if (appButton.allowManualStart == YES) {
            if (@available(macOS 10.15, *)) {
                NSWorkspaceOpenConfiguration *openConfiguration = [NSWorkspaceOpenConfiguration new];
                openConfiguration.activates = YES;
                openConfiguration.addsToRecentItems = NO;
                openConfiguration.allowsRunningApplicationSubstitution = NO;
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:appURL configuration:openConfiguration completionHandler:^(NSRunningApplication * _Nullable app, NSError * _Nullable error) {
                    if (error) {
                        DDLogError(@"Application with Bundle ID %@ at %@ couldn't be opened with error %@", bundleID, appURL, error);
                    } else {
                        DDLogInfo(@"Application with Bundle ID %@ at %@ was opened successfully.", bundleID, appURL);
                    }
                }];
            }
        } else {
            // Manual start not allowed, show alert (TODO)
            DDLogInfo(@"Manually starting application with Bundle ID %@ at %@ is not allowed in current settings.", bundleID, appURL);
        }
    }
}


- (void) restartButtonPressed
{
    // Get custom (if it was set) or standard restart exam text
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *restartExamText = [preferences secureStringForKey:@"org_safeexambrowser_SEB_restartExamText"];
    if (restartExamText.length == 0) {
        restartExamText = NSLocalizedString(@"Back to Start",nil);
    }
    
    // Check if restarting is protected with the quit/unlock password (and one is set)
    NSString *hashedQuitPassword = [preferences secureObjectForKey:@"org_safeexambrowser_SEB_hashedQuitPassword"];
    
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_restartExamPasswordProtected"] && ![hashedQuitPassword isEqualToString:@""])
    {
        // if quit/unlock password is set, then restrict quitting
        NSMutableParagraphStyle *textParagraph = [[NSMutableParagraphStyle alloc] init];
        textParagraph.lineSpacing = 5.0;
        NSMutableAttributedString *dialogText = [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@\n", NSLocalizedString(@"Enter quit/unlock password:",nil)] attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:NSFont.systemFontSize], NSParagraphStyleAttributeName:textParagraph}].mutableCopy;
        
        NSAttributedString *information = [[NSAttributedString alloc] initWithString:NSLocalizedString(@"(This function doesn't log you out if you are logged in on a website)", @"") attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:NSFont.smallSystemFontSize]}];
        [dialogText appendAttributedString:information];
        
        if ([self showEnterPasswordDialogAttributedText:dialogText.copy
                                         modalForWindow:self.browserController.mainBrowserWindow
                                            pseudoModal:NO
                                            windowTitle:restartExamText] == SEBEnterPasswordCancel) {
            return;
        }
        NSString *password = [self.enterPassword stringValue];
        
        SEBKeychainManager *keychainManager = [[SEBKeychainManager alloc] init];
        if ([keychainManager hashedString:hashedQuitPassword matchesPassword:password]) {
            // if the correct quit/unlock password was entered, restart the exam
            [self.browserController backToStartCommand];
        } else {
            // Wrong quit password was entered
            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:restartExamText];
            [modalAlert setInformativeText:NSLocalizedString(@"Wrong quit/unlock password.", @"")];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
            [modalAlert setAlertStyle:NSAlertStyleCritical];
            void (^backToStartButtonOK)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
            };
            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))backToStartButtonOK];
        };
    } else {
        // If no quit password is required, then confirm quitting
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:restartExamText];
        [modalAlert setInformativeText:[NSString stringWithFormat:@"%@\n\n%@",
                                        NSLocalizedString(@"Are you sure?", @""),
                                        NSLocalizedString(@"(This function doesn't log you out if you are logged in on a website)", @"")
                                        ]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleWarning];
        void (^backToStartConfirmed)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            switch(answer)
            {
                case NSAlertFirstButtonReturn:
                    return; //Cancel: don't restart exam
                default:
                    DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Not invoking Back to Start.", (long)answer);
                case NSAlertSecondButtonReturn:
                {
                    [self.browserController backToStartCommand];
                }
            }
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))backToStartConfirmed];
    }
}


- (void) reloadButtonPressed
{
    [self.browserController reloadCommand];
}


- (void) setReloadButtonEnabled:(BOOL)enabled
{
    _reloadPageUIElement.enabled = enabled;
}


- (void) batteryButtonPressed
{
    
}


- (void) quitButtonPressed
{
    // Post a notification that SEB should conditionally quit
    [[NSNotificationCenter defaultCenter]
     postNotificationName:@"requestQuitNotification" object:self];
}


- (IBAction) searchText:(id)sender
{
    [self.browserController.activeBrowserWindow searchText];
}

- (IBAction) searchTextNext:(id)sender
{
    [self.browserController.activeBrowserWindow searchTextNext];
}

- (IBAction) searchTextPrevious:(id)sender
{
    [self.browserController.activeBrowserWindow searchTextPrevious];
}


- (void) openURLs:(NSArray<NSURL *> *)urls withAppAtURL:(NSURL *)appURL bundleID:(NSString *)bundleID
{
    if (@available(macOS 10.15, *)) {
        if (!appURL) {
            appURL = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bundleID];
        }
        if (appURL) {
            NSWorkspaceOpenConfiguration *openConfiguration = [NSWorkspaceOpenConfiguration new];
            openConfiguration.activates = YES;
            openConfiguration.addsToRecentItems = NO;
            openConfiguration.allowsRunningApplicationSubstitution = NO;
            if (urls.count > 0) {
                [[NSWorkspace sharedWorkspace] openURLs:urls withApplicationAtURL:appURL configuration:openConfiguration completionHandler:^(NSRunningApplication * _Nullable app, NSError * _Nullable error) {
                    if (error) {
                        DDLogError(@"URLs %@ couldn't be opened with application Bundle ID %@ at %@! Error: %@", urls, bundleID, appURL, error);
                    } else {
                        DDLogInfo(@"URLs %@ were opened successfully with application Bundle ID %@ at %@.", urls, bundleID, appURL);
                    }
                }];
            } else {
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:appURL configuration:openConfiguration completionHandler:^(NSRunningApplication * _Nullable app, NSError * _Nullable error) {
                    if (error) {
                        DDLogError(@"Application with Bundle ID %@ at %@ couldn't be opened with error %@", bundleID, appURL, error);
                    } else {
                        DDLogInfo(@"Application with Bundle ID %@ at %@ was opened successfully.", bundleID, appURL);
                    }
                }];
            }
        }
    }
}


- (NSModalResponse) showEnterPasswordDialog:(NSString *)text 
                             modalForWindow:(NSWindow *_Nullable)window
                                pseudoModal:(BOOL)pseudoModal
                                windowTitle:(NSString *)title
{
    NSAttributedString *attributedText = [[NSAttributedString alloc] initWithString:text attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:NSFont.systemFontSize]}];
    return [self showEnterPasswordDialogAttributedText:attributedText modalForWindow:window pseudoModal:pseudoModal windowTitle:title];
}
    
    
- (NSModalResponse) showEnterPasswordDialogAttributedText:(NSAttributedString *)text 
                                           modalForWindow:(NSWindow *)window
                                              pseudoModal:(BOOL)pseudoModal
                                              windowTitle:(NSString *)title
{
    [self.enterPassword setStringValue:@""]; //reset the enterPassword NSSecureTextField

    // If the (main) browser window is full screen, we don't show the dialog as sheet
    if (window == self.browserController.mainBrowserWindow && self.browserController.mainBrowserWindow.isFullScreen) {
        DDLogDebug(@"%s Not showing the dialog on a full screen browser window", __FUNCTION__);
        window = nil;
    }
    
    if (@available(macOS 12.0, *)) {
    } else {
        if (@available(macOS 11.0, *)) {
            if (!window && (_isAACEnabled || _wasAACEnabled)) {
                window = self.browserController.mainBrowserWindow;
            }
        }
    }

    // If the dialog needs to be shown application modal
    if (!window) {
        // block opening other modal alerts while the password dialog is open
        [_modalAlertWindows addObject:enterPasswordDialogWindow];
    }
    
    // Add the alert title string to the dialog text if the alert will be presented as sheet on a window
    if (window && title.length > 0) {
        NSMutableParagraphStyle *textParagraph = [[NSMutableParagraphStyle alloc] init];
        textParagraph.lineSpacing = 5.0;
        NSMutableAttributedString *dialogText = [[NSAttributedString alloc] initWithString:
                                                 [NSString stringWithFormat:@"%@\n", title]
                                                                                attributes:@{NSFontAttributeName:[NSFont boldSystemFontOfSize:NSFont.systemFontSize], NSParagraphStyleAttributeName:textParagraph}].mutableCopy;
        
        [dialogText appendAttributedString:text];
        text = dialogText.copy;
    } else if (title) {
        enterPasswordDialogWindow.title = title;
    }
    [enterPasswordDialog setAttributedStringValue:text];
    
    NSInteger returnCode = NSModalResponseCancel;
    if (!pseudoModal) {
        _pseudoModalWindow = NO;
        NSWindow *windowToShowModalFor;
        if (@available(macOS 12.0, *)) {
        } else {
            if (@available(macOS 11.0, *)) {
                windowToShowModalFor = window;
            }
        }
        // Explicitly set elevated window level as NSWindow setLevel: swizzle
        // may not work reliably after AAC to SEB kiosk mode transition
        if (!windowToShowModalFor) {
            [enterPasswordDialogWindow newSetLevel:NSMainMenuWindowLevel+6];
        }
        [NSApp beginSheet: enterPasswordDialogWindow
           modalForWindow: windowToShowModalFor
            modalDelegate: nil
           didEndSelector: nil
              contextInfo: nil];
        returnCode = [NSApp runModalForWindow: enterPasswordDialogWindow];
        // Dialog is up here.
        [NSApp endSheet: enterPasswordDialogWindow];
        [enterPasswordDialogWindow orderOut: self];
        [self removeAlertWindow:enterPasswordDialogWindow];
    } else {
        _pseudoModalWindow = YES;
        [enterPasswordDialogWindow setLevel:NSScreenSaverWindowLevel+2];
        NSWindowController *windowController = [[NSWindowController alloc] initWithWindow:enterPasswordDialogWindow];
        [windowController showWindow:nil];
        returnCode = SEBEnterPasswordCancel;
    }
    return returnCode;
}

- (void) showEnterPasswordDialogClose
{
    NSString *password = [self.enterPassword stringValue];
    SEBKeychainManager *keychainManager = [[SEBKeychainManager alloc] init];
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *hashedQuitPassword = [preferences secureObjectForKey:@"org_safeexambrowser_SEB_hashedQuitPassword"];
    if ([keychainManager hashedString:hashedQuitPassword matchesPassword:password]) {
        // if the correct quit password was entered
        DDLogInfo(@"Correct quit password entered");
        [self exitSEB]; // Force quit SEB
    }
}


- (IBAction) okEnterPassword: (id)sender {
    if (!self.pseudoModalWindow) {
        [NSApp stopModalWithCode:SEBEnterPasswordOK];
    } else {
        [self showEnterPasswordDialogClose];
    }
}


- (IBAction) cancelEnterPassword: (id)sender {
    [NSApp stopModalWithCode:SEBEnterPasswordCancel];
    [enterPasswordDialogWindow orderOut: self];
    [self.enterPassword setStringValue:@""];
}


- (void) showEnterUsernamePasswordDialog:(NSString *)text
                          modalForWindow:(NSWindow *)window
                             windowTitle:(NSString *)title
                                username:(NSString *)username
                           modalDelegate:(id)modalDelegate
                          didEndSelector:(SEL)didEndSelector
{
    // Remember the delegate and selector of the sender
    senderModalDelegate = modalDelegate;
    senderDidEndSelector = didEndSelector;
    
    // Preset (or clear) the username field
    [usernameTextField setStringValue:username];
    // Reset the password field
    [passwordSecureTextField setStringValue:@""];
    
    // If there isn't a preset username (from a previous, failed attempt), move cursor
    // to the username field, otherwise to the password field
    if (username.length == 0) {
        [enterUsernamePasswordDialogWindow makeFirstResponder:usernameTextField];
    } else {
        [enterUsernamePasswordDialogWindow makeFirstResponder:passwordSecureTextField];
    }
    if (title) enterUsernamePasswordDialogWindow.title = title;
    [enterUsernamePasswordText setStringValue:text];
    
    // If the (main) browser window is full screen, we don't show the dialog as sheet
    if (window && (self.browserController.mainBrowserWindow.isFullScreen || self.settingsOpen)) {
        window = nil;
    }
    
    // If the dialog needs to be shown application modal
    if (!window) {
        // Add password dialog to open modal alerts
        [_modalAlertWindows addObject:enterPasswordDialogWindow];
    }
    
    if (@available(macOS 12.0, *)) {
    } else {
        if (@available(macOS 11.0, *)) {
            if (!window && (_isAACEnabled || _wasAACEnabled)) {
                window = self.browserController.mainBrowserWindow;
            }
        }
    }

    // Explicitly set elevated window level as NSWindow setLevel: swizzle
    // may not work reliably after AAC to SEB kiosk mode transition
    if (!window) {
        [enterUsernamePasswordDialogWindow newSetLevel:NSMainMenuWindowLevel+6];
    }
    [NSApp beginSheet: enterUsernamePasswordDialogWindow
       modalForWindow: window
        modalDelegate: self
       didEndSelector: @selector(sheetDidEnd:returnCode:contextInfo:)
          contextInfo: nil];
}


- (IBAction) okEnterUsernamePassword: (id)sender {
    [NSApp endSheet:enterUsernamePasswordDialogWindow returnCode:SEBEnterPasswordOK];
    [self removeAlertWindow:enterPasswordDialogWindow];
}


- (IBAction) cancelEnterUsernamePassword: (id)sender {
    [NSApp endSheet:enterUsernamePasswordDialogWindow returnCode:SEBEnterPasswordCancel];
    // Reset the username field (password is always reset whenever the dialog is displayed)
    [usernameTextField setStringValue:@""];
    [self removeAlertWindow:enterPasswordDialogWindow];
}


- (void) hideEnterUsernamePasswordDialog
{
    [NSApp endSheet:enterUsernamePasswordDialogWindow returnCode:SEBEnterPasswordAborted];
    // Reset the user name field (password is always reset whenever the dialog is displayed)
    [usernameTextField setStringValue:@""];
    [self removeAlertWindow:enterPasswordDialogWindow];
}


- (void)sheetDidEnd:(NSWindow *)sheet returnCode:(NSInteger)returnCode contextInfo:(void *)contextInfo
{
    DDLogDebug(@"sheetDidEnd with return code: %ld", (long)returnCode);
    
    [sheet orderOut: self];
    [self removeAlertWindow:enterPasswordDialogWindow];

    IMP imp = [senderModalDelegate methodForSelector:senderDidEndSelector];
    void (*func)(id, SEL, NSString*, NSString*, NSInteger) = (void *)imp;
    func(senderModalDelegate, senderDidEndSelector, usernameTextField.stringValue, passwordSecureTextField.stringValue, returnCode);
}


#pragma mark - Open/Close Preferences

- (BOOL) settingsOpen
{
    return [self.preferencesController preferencesAreOpen];
}


- (IBAction) openPreferences:(id)sender {
    DDLogInfo(@"%s", __FUNCTION__);
    if (!(_screenProctoringController && _screenProctoringController.sessionIsClosing)) {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        if (lockdownWindows.count == 0 && [preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowPreferencesWindow"]) {
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
            if (!self.settingsOpen) {
                // Load admin password from the system's user defaults database
                NSString *hashedAdminPW = [preferences secureObjectForKey:@"org_safeexambrowser_SEB_hashedAdminPassword"];
                if (![hashedAdminPW isEqualToString:@""]) {
                    // If admin password is set, then restrict access to the preferences window
                    if ([self showEnterPasswordDialog:NSLocalizedString(@"Enter administrator password:",nil) modalForWindow:self.browserController.mainBrowserWindow pseudoModal:NO windowTitle:@""] == SEBEnterPasswordCancel) {
                        return;
                    }
                    NSString *password = [self.enterPassword stringValue];
                    SEBKeychainManager *keychainManager = [[SEBKeychainManager alloc] init];
                    if (![keychainManager hashedString:hashedAdminPW matchesPassword:password]) {
                        //if hash of entered password is not equal to the one in preferences
                        // Wrong admin password was entered
                        NSAlert *modalAlert = [self newAlert];
                        [modalAlert setMessageText:NSLocalizedString(@"Wrong Admin Password", @"")];
                        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"If you don't enter the correct %@ administrator password, then you cannot open preferences.", @""), SEBShortAppName]];
                        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                        [modalAlert setAlertStyle:NSAlertStyleWarning];
                        void (^wrongPasswordEnteredOK)(NSModalResponse) = ^void (NSModalResponse answer) {
                            [self removeAlertWindow:modalAlert.window];
                        };
                        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))wrongPasswordEnteredOK];
                        return;
                    }
                }
                if (_isAACEnabled == NO) {
                    // Switch the kiosk mode temporary off and override settings for menu bar: Show it while prefs are open
                    [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
                    [self switchKioskModeAppsAllowed:YES overrideShowMenuBar:YES];
                    // Close the black background covering windows
                    [self closeCapWindows];
                    // Show the Config menu (in menu bar)
                    [configMenu setHidden:NO];
                }
                
                // Check if the running prohibited processes window is open and close it if yes
                if (_processListViewController) {
                    [self closeProcessListWindow];
                }
                
                // Show preferences window
                DDLogInfo(@"%s: Open Settings window.", __FUNCTION__);
                [self.preferencesController openPreferencesWindow];
                
            } else {
                // Show preferences window
                DDLogInfo(@"%s: Settings already open, just show Window", __FUNCTION__);
                // Release preferences window so buttons get enabled properly for the local client settings mode
                [self.preferencesController releasePreferencesWindow];
                // Re-initialize and open preferences window
                [self.preferencesController initPreferencesWindow];
                [self.preferencesController reopenPreferencesWindow];
                [self.preferencesController showPreferencesWindow:nil];
            }
        }
    }
}


- (void)closePreferencesWindow
{
    // Release preferences window so buttons get enabled properly for the local client settings mode
    [self.preferencesController releasePreferencesWindow];
    [self.preferencesController initPreferencesWindow];
}


- (void)preferencesClosed:(NSNotification *)notification
{
    DDLogInfo(@"Preferences window closed, no reconfiguration necessary");
    [configMenu setHidden:YES];

    [self updateAACAvailablility];
    if (_startingUp) {
        [self preferencesOpenedWhileStartingUpNowClosing];
    } else {
        [self performAfterPreferencesClosedActions];
        
        // Update URL filter flags and rules
        [[SEBURLFilter sharedSEBURLFilter] updateFilterRulesWithStartURL:self.startURL];
        // Update URL filter ignore rules
        [[SEBURLFilter sharedSEBURLFilter] updateIgnoreRuleList];
        
        // Reinforce kiosk mode after a delay, so eventually visible fullscreen apps get hidden again
        [self performSelector:@selector(reinforceKioskMode) withObject: nil afterDelay: 1];
    }
}


- (void)preferencesClosedRestartSEB:(NSNotification *)notification
{
    [configMenu setHidden:YES];
    
    [self updateAACAvailablility];
    if (_startingUp) {
        [self preferencesOpenedWhileStartingUpNowClosing];
    } else {
        DDLogInfo(@"Preferences window closed, reconfiguring to new settings");

        [self performAfterPreferencesClosedActions];
        
        [self sessionQuitRestart:YES];

        // Reinforce kiosk mode after a delay, so eventually visible fullscreen apps get hidden again
        [self performSelector:@selector(reinforceKioskMode) withObject: nil afterDelay: 1];
    }
}


- (void)preferencesOpenedWhileStartingUpNowClosing
{
    if (!quittingMyself) {
        DDLogInfo(@"Preferences window was opened while starting up SEB, continue now to start up.");
        // We need to reset this flag, as settings to be opened are already active
        _openingSettings = NO;
        [self didFinishLaunchingWithSettings];
    } else {
        DDLogInfo(@"Preferences window was opened while starting up SEB, and quit was selected while the Preferences window was still open.");
    }
}


- (void)performAfterPreferencesClosedActions
{
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    
    [preferences setSecureBool:NO forKey:@"org_safeexambrowser_elevateWindowLevels"];
    
    if (_isAACEnabled == NO) {
        // Open new covering background windows on all currently available screens
        DDLogInfo(@"Preferences window closed, reopening cap windows.");
        [self coverScreens];
    }
    
    // Change window level of all open browser windows to normal levels
    // this helps to get rid of full screen apps on separate spaces (on other displays)
    [self.browserController browserWindowsChangeLevelAllowApps:YES];
    
    if (_isAACEnabled == NO) {
        // Switch the kiosk mode on again
        [self setElevateWindowLevels];
        
        BOOL allowSwitchToThirdPartyApps = ![preferences secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"];
        [self switchKioskModeAppsAllowed:allowSwitchToThirdPartyApps overrideShowMenuBar:NO];
    }
}


- (void) requestedShowAbout:(NSNotification *)notification
{
    [self showAbout:self];
}

- (IBAction)showAbout:(id)sender
{
    if (_alternateKeyPressed == NO) {
        [self.aboutWindow setStyleMask:NSWindowStyleMaskBorderless];
        [self.aboutWindow center];
        //[self.aboutWindow orderFront:self];
        //[self.aboutWindow setLevel:NSMainMenuWindowLevel];
        [NSApp runModalForWindow:self.aboutWindow];
    }
}


- (void) requestedShowHelp:(NSNotification *)notification
{
    [self showHelp:self];
}


// Load manual page URL in new browser window
- (IBAction) showHelp: (id)sender
{
    NSString *urlString = SEBHelpPage;
    // Open new browser window containing WebView and show it
    [self.browserController openAndShowWebViewWithURL:[NSURL URLWithString:urlString] configuration:nil];
}


- (void) closeDocument:(id)document
{
    [document close];
}


- (IBAction)shareConfigFormatSelected:(id)sender
{
    [[NSUserDefaults standardUserDefaults] setSecureInteger:_shareConfigFormatPopUpButton.indexOfSelectedItem forKey:@"org_safeexambrowser_shareConfigFormat"];
    _shareConfigUncompressedButton.hidden = !_preferencesController.canSavePlainText;
}

- (IBAction)shareConfigUncompressedSelected:(id)sender
{
    [[NSUserDefaults standardUserDefaults] setSecureBool:_shareConfigUncompressedButton.state forKey:@"org_safeexambrowser_shareConfigUncompressed"];
}


#pragma mark - Quitting/Restarting Sessions and SEB

- (IBAction) requestedQuit:(id)sender
{
    DDLogDebug(@"%s sender: %@ (class %@)", __FUNCTION__, sender, [sender class]);
    BOOL quittingFromSPSCacheUpload = NO;
    id senderObject;
    if ([sender respondsToSelector:@selector(object)]) {
        senderObject = [sender object];
        Class senderClass = [senderObject class];
        DDLogDebug(@"%s sender.object: %@, object.class: %@", __FUNCTION__, senderObject, senderClass);
        quittingFromSPSCacheUpload = [senderClass isEqualTo:TransmittingCachedScreenShotsViewController.class];
    }
    if (!quittingFromSPSCacheUpload && _screenProctoringController && _screenProctoringController.sessionIsClosing) {
        return;
    }
    // Load quitting preferences from the system's user defaults database
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *hashedQuitPassword = [preferences secureObjectForKey:@"org_safeexambrowser_SEB_hashedQuitPassword"];
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_allowQuit"] == YES) {
        NSWindow *currentMainWindow = self.browserController.mainBrowserWindow;
        if (self.settingsOpen ) {
            currentMainWindow = self.preferencesController.preferencesWindow;
            DDLogDebug(@"Preferences are open, displaying according alerts as sheet on window %@", currentMainWindow);
        }
        // if quitting SEB is allowed
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];

        if (quittingFromSPSCacheUpload) {
            currentMainWindow = nil;
        }
        
        if (![hashedQuitPassword isEqualToString:@""]) {
            DDLogInfo(@"%s Displaying quit password alert", __FUNCTION__);
            // if quit password is set, then restrict quitting
            if ([self showEnterPasswordDialog:NSLocalizedString(@"Enter quit password:", @"") modalForWindow:currentMainWindow pseudoModal:quittingFromSPSCacheUpload windowTitle:@""] == SEBEnterPasswordCancel) return;
            NSString *password = [self.enterPassword stringValue];
            
            SEBKeychainManager *keychainManager = [[SEBKeychainManager alloc] init];
            if ([keychainManager hashedString:hashedQuitPassword matchesPassword:password]) {
                // if the correct quit password was entered
                DDLogInfo(@"Correct quit password entered");
                if (!quittingFromSPSCacheUpload) {
                    [self quitSEBOrSession]; // Quit SEB or the exam session
                } else {
                    // Quit from uploading cached screen shots: Don't confirm quitting
                    [self quitFromTransmittingCachedScreenShots];
                }

            } else {
                // Wrong quit password was entered
                DDLogInfo(@"Wrong quit password entered");
                if (!quittingFromSPSCacheUpload) {
                    NSAlert *modalAlert = [self newAlert];
                    [modalAlert setMessageText:NSLocalizedString(@"Wrong Quit Password", @"")];
                    [modalAlert setInformativeText:NSLocalizedString(@"If you don't enter the correct quit password, then you cannot quit.", @"")];
                    [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
                    [modalAlert setAlertStyle:NSAlertStyleWarning];
                    void (^wrongPasswordEnteredOK)(NSModalResponse) = ^void (NSModalResponse answer) {
                        [self removeAlertWindow:modalAlert.window];
                    };
                    [self runModalAlert:modalAlert conditionallyForWindow:currentMainWindow completionHandler:(void (^)(NSModalResponse answer))wrongPasswordEnteredOK];
                }
            }
        } else {
            // If no quit password is required, then confirm quitting, with default option "Quit"
            DDLogInfo(@"%s No quit password required, continue", __FUNCTION__);
            if (!quittingFromSPSCacheUpload) {
                [self sessionQuitRestartIgnoringQuitPW:NO];
            } else {
                // Quit from uploading cached screen shots: Don't confirm quitting
                [self quitFromTransmittingCachedScreenShots];
            }
        }
    }
}

// Quit from uploading cached screen shots and don't confirm quitting SEB/Session
- (void) quitFromTransmittingCachedScreenShots
{
    [self closeTransmittingCachedScreenShotsWindow:^{
        [self.screenProctoringController continueClosingSessionWithCompletionHandler:^{
            self->_screenProctoringController = nil;
            [self sessionQuitRestart:NO];
        }];
    }];
}


- (void) quitLinkDetected:(NSNotification *)notification
{
    DDLogInfo(@"Quit Link invoked");
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    BOOL restart = NO;
    if (!(self.startingExamFromSEBServer || self.establishingSEBServerConnection || self.sebServerConnectionEstablished)) {
        restart = [preferences secureBoolForKey:@"org_safeexambrowser_SEB_quitURLRestart"];
    }
    if ([preferences secureBoolForKey:@"org_safeexambrowser_SEB_quitURLConfirm"]) {
        [self sessionQuitRestartIgnoringQuitPW:restart];
    } else {
        [self sessionQuitRestart:restart];
    }
}


// Confirm quitting, with default option "Quit"
- (void)sessionQuitRestartIgnoringQuitPW:(BOOL)restart
{
    DDLogDebug(@"%s Displaying confirm quit alert", __FUNCTION__);
    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
    NSAlert *modalAlert = [self newAlert];
    [modalAlert setMessageText:restart ? NSLocalizedString(@"Restart Session", @"") : (!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Quit %@", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Quit Session", @""))];
    [modalAlert setInformativeText:restart ? NSLocalizedString(@"Are you sure you want to restart this session?", @"") : (!self.quittingSession ? [NSString stringWithFormat:NSLocalizedString(@"Are you sure you want to quit %@?", @""), SEBFullAppNameClassic] : NSLocalizedString(@"Are you sure you want to quit this session?", @""))];
    [modalAlert addButtonWithTitle:restart ? NSLocalizedString(@"Restart", @"") : NSLocalizedString(@"Quit", @"")];
    [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
    [modalAlert setAlertStyle:NSAlertStyleWarning];
    void (^quitSEBAnswer)(NSModalResponse) = ^void (NSModalResponse answer) {
        [self removeAlertWindow:modalAlert.window];
        switch(answer)
        {
            case NSAlertFirstButtonReturn:
                if (self.settingsOpen) {
                    DDLogInfo(@"Confirmed to quit, preferences window is open");
                    [self.preferencesController quitSEB:self];
                } else {
                    DDLogInfo(@"Confirmed to %@ %@", restart ? @"restart" : @"quit", !self.quittingSession ? SEBShortAppName : @"exam session");
                    [self sessionQuitRestart:restart];
                }
                return;
            default:
            {
                DDLogDebug(@"%s canceled quit alert with NSModalResponse %ld.", __FUNCTION__, (long)answer);
                return; //Cancel: don't quit
            }
        }
    };
    [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))quitSEBAnswer];
}


// Quit or restart session without asking for confirmation

- (void) sessionQuitRestart:(BOOL)restart
{
    DDLogDebug(@"%s restart: %d", __FUNCTION__, restart);
    _openingSettings = NO;

    // In case of AAC Multi App Mode, we have to terminate running permitted applications
    [self terminateApplications:@[] processes:@[] starting:NO restarting:restart callback:nil selector:nil];
}

- (void) sessionQuitRestartContinue:(BOOL)restart
{
    DDLogDebug(@"%s restart: %d", __FUNCTION__, restart);

    NSArray *permittedProcesses = [ProcessManager sharedProcessManager].permittedProcesses;
    if (permittedProcesses.count > 0) {
        BOOL removedSavedWindowState = [self.assessmentConfigurationManager removeSavedAppWindowStateWithPermittedApplications:permittedProcesses];
        DDLogInfo(@"Removing saved window state for permitted applications before quitting SEB was %@successful.", removedSavedWindowState ? @"" : @"not ");
    }

    [AccessibilityFeaturesManager restoreVoiceOver];

    // Stop/Reset proctoring
    [self stopProctoringWithCompletion:^{
        DDLogDebug(@"%s Conditionally closed (optional) proctoring", __FUNCTION__);
        [self conditionallyCloseSEBServerConnectionWithRestart:restart completion:^(BOOL restart) {
            self.establishingSEBServerConnection = NO;
            DDLogDebug(@"%s Conditionally closed (optional) SEB Server connection (restart: %d)", __FUNCTION__, restart);
            run_on_ui_thread(^{
                [self didCloseSEBServerConnectionRestart:restart];
            });
        }];
    }];
}


- (void) quitSEBOrSession
{
    DDLogDebug(@"[SEBController quitSEBOrSession]");
    if (self.quittingSession) {
        [NSUserDefaults setUserDefaultsPrivate:NO];
        [self updateAACAvailablility];
        [self requestedRestart];
    } else {
        [self requestedExit:nil];
    }
}


/// Restart SEB
///
- (void)requestedRestart
{
    DDLogInfo(@"---------- RESTARTING SEB SESSION -------------");

    // Log why SEB is restarting. The deployed client-settings reconfigure that triggers the
    // first restart at launch runs very early (in -init, before the persistent file logger
    // is (re)initialized in -initializeLogger), so its own log lines land in the temporary
    // startup log file rather than this session's log. Logging the reason here makes the
    // cause of the restart visible in the running session's log.
    if (_isReconfiguringToMDMConfig) {
        DDLogInfo(@"Restart reason: SEB was reconfigured with deployed client settings (a SEBClientSettings.seb in /Library/Preferences/, per-user or all-users) or an MDM-provided configuration.");
    } else {
        DDLogInfo(@"Restart reason: the exam session was reconfigured or a restart was requested (e.g. opening a config file/link, closing the Preferences window, or restarting the session).");
    }

    // #630: Handle the collision between the deployed client-settings reconfigure and a
    // config the user opened while SEB was still starting up. When a SEBClientSettings.seb
    // is deployed in /Library/Preferences/, SEB reconfigures + restarts on every launch:
    // -reconfigureClientWithSebClientSettingsCallback sets _isReconfiguringToMDMConfig and
    // calls -serverSessionQuitRestart: → this method. If the user simultaneously opened an
    // exam config (by double-clicking a .seb file or via a seb:// link), this "restart" is
    // really part of startup, not a restart of a running session, and running the full
    // restart collides with the startup the config open drives:
    //   • Path A (config file): the open was deferred in -application:openFile: and never
    //     honored (-applicationDidFinishLaunchingProceed skips it while
    //     _isReconfiguringToMDMConfig is set) and the stale _openingSettings flag aborts
    //     -conditionallyInitSEBWithCallback: → SEB hangs with no lockdown / no window.
    //   • Path B (seb:// URL): the open already applied the exam config and started
    //     -didFinishLaunchingWithSettings, so this restart initialises the session a second
    //     time and the leftover start path then falsely detects the exam as "re-opened"
    //     (locked) → red lock screen.
    // _openedURL is set in both -application:openFile: and -application:openURLs: and is
    // only reset below, so it reliably marks "a config open is in flight during startup".
    // In that case, don't run the competing restart; let the config open drive startup
    // (opening the deferred file first, if any). This matches a normal config-open launch,
    // where _openedURL likewise stays set for the whole session.
    if (_startingUp && _openedURL) {
        _isReconfiguringToMDMConfig = NO;
        if (_openingSettings && _openingSettingsFileURL) {
            // Path A: open the deferred config file on top of the just-applied client
            // settings so its exam session starts.
            NSURL *deferredFileURL = _openingSettingsFileURL;
            _openingSettingsFileURL = nil;
            _openingSettings = NO;
            DDLogInfo(@"Client settings were applied while a config file was opened during startup; now opening the deferred config file: %@", deferredFileURL);
            [self openFile:deferredFileURL];
        } else {
            // Path B: the seb:// config URL open already applied the exam config and started
            // startup; aborting this redundant restart lets that startup finish and start
            // the exam session exactly once.
            DDLogInfo(@"Client settings were applied while a config URL was opened during startup; aborting redundant restart so the config URL startup can finish.");
        }
        return;
    }

    _restarting = YES;
    _conditionalInitAfterProcessesChecked = NO;
    _openedURL = NO;

    // If this was a secured exam, we remove it from the list of running exams,
    // otherwise it would be locked next time it is started again
    if (currentExamConfigKey) {
        [self.sebLockedViewController removeLockedExam:currentExamStartURL configKey: currentExamConfigKey];
    }
    
    // Check if the running prohibited processes window is open and close it if yes
    if (_processListViewController) {
        [self closeProcessListWindow];
    }

    // Reset SEB Browser
    [self.browserController resetBrowser];
    
    // Clear private pasteboard
    [self.browserController clearPrivatePasteboard];
    
    if (_batteryController && !_establishingSEBServerConnection) {
        [_batteryController stopMonitoringBattery];
        _batteryController = nil;
    }

    if (_wifiController && !_establishingSEBServerConnection) {
        [_wifiController stopMonitoringWiFi];
        _wifiController = nil;
    }
    sebDockItemWiFi = nil;
    
    // Re-Initialize file logger if logging enabled
    [self initializeLogger];

    // Location Services for the reconfigured session is NOT requested here: at this point the
    // previous AAC session is still active, so a prompt would be hidden behind the locked-down
    // UI. For an AAC session it is requested later, while AAC is off, just before the
    // (re)started assessment session begins (see -conditionallyStartAACWithCallback:).
    [self conditionallyInitSEBWithCallback:self selector:@selector(requestedRestartProcessesChecked)];
}


- (void)requestedRestartProcessesChecked
{
    DDLogDebug(@"%s", __FUNCTION__);
    
    // Check for command key being held down
    NSEventModifierFlags modifierFlags = [NSEvent modifierFlags];
    BOOL cmdKeyDown = (0 != (modifierFlags & NSEventModifierFlagCommand));
    if (cmdKeyDown) {
        if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_enableAppSwitcherCheck"]) {
            // Show alert that keys were hold while starting SEB
            DDLogError(@"Command key is pressed while restarting SEB, show dialog asking to release it.");
            NSAlert *modalAlert = [self newAlert];
            [modalAlert setMessageText:NSLocalizedString(@"Holding Command Key Not Allowed!", @"")];
            [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Holding the Command key down while restarting %@ is not allowed, release it to continue.", @""), SEBShortAppName]];
            [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
            [modalAlert setAlertStyle:NSAlertStyleCritical];
            void (^cmdKeyHeldProceed)(NSModalResponse) = ^void (NSModalResponse answer) {
                [self removeAlertWindow:modalAlert.window];
                [self requestedRestartProcessesChecked];
            };
            [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))cmdKeyHeldProceed];
            return;
        } else {
            DDLogWarn(@"Command key is pressed, but not forbidden in current settings");
        }
    }
    [self requestedRestartProcessesCmdKeyChecked];
}


- (void)requestedRestartProcessesCmdKeyChecked
{
    // Adjust screen shot blocking
    [self.systemManager adjustScreenCapture];
    
    [self setElevateWindowLevels];

    // Reopen main browser window and load start URL
    DDLogDebug(@"%s re-openMainBrowserWindow", __FUNCTION__);
    
    // Reset session state here, to prevent overriden lock screens for Siri etc. to appear too early
    self.sessionState = nil;
    
    [self startExamWithFallback:NO];

    // Adjust screen locking
    [self adjustScreenLocking:nil];

    // If this restart actually completed SEB's startup, finish startup here. A deployed
    // client-settings reconfigure (SEBClientSettings.seb in /Library/Preferences/) starts
    // the session via -requestedRestart (see -reconfigureClientWithSebClientSettingsCallback
    // → -serverSessionQuitRestart:) rather than via -didFinishLaunchingWithSettingsProcessesChecked,
    // which is the only other place that clears _startingUp and finishes initialization.
    // Without clearing it here, _startingUp would stay true for the whole client-settings
    // session, so the first in-session config open (e.g. a seb:// exam link) would be
    // misrouted through the startup path (-didOpenSettings → -didFinishLaunchingWithSettings)
    // instead of a reconfigure (-requestedRestart) — applying the new config inconsistently
    // (e.g. keeping the client-settings start URL while using the exam config's quit
    // password) — see issue #630. Guarded by _startingUp so normal in-session restarts,
    // where startup already finished, are unaffected.
    if (_startingUp) {
        _startingUp = false;
        [self performSelector:@selector(performAfterStartActions:) withObject: nil afterDelay: 2];
    }
    
    // ToDo: Opening of additional resources (but not only here, also when starting SEB)
    //    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    //    NSArray *additionalResources = [preferences secureArrayForKey:@"org_safeexambrowser_SEB_additionalResources"];
    //    for (NSDictionary *resource in additionalResources) {
    //        if ([resource valueForKey:@"active"] == [NSNumber numberWithBool:YES]) {
    //            NSString *resourceURL = [resource valueForKey:@"URL"];
    //            NSString *resourceTitle = [resource valueForKey:@"title"];
    //            if ([resource valueForKey:@"autoOpen"] == [NSNumber numberWithBool:YES]) {
    //                [self openResourceWithURL:resourceURL andTitle:resourceTitle];
    //            }
    //        }
    //    }
    _restarting = NO;
}


- (void) conditionallyCloseSEBServerConnectionWithRestart:(BOOL)restart completion:(void (^)(BOOL))completion
{
    if (self.startingExamFromSEBServer || self.establishingSEBServerConnection || self.sebServerConnectionEstablished) {

        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"Disconnecting from SEB Server", @""), SEBShortAppName]];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"If SEB Server doesn't respond for a while, you can forcibly close the connection", @""), SEBShortAppName, SEBShortAppName]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Force Close", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];

        void (^forceCloseConnection)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            DDLogInfo(@"User decided to force close SEB Server connection");
            [self.serverController cancelQuitSessionWithRestart:restart completion:completion];
        };
        
        void (^closeDisconnetingAlertCompletion)(BOOL) = ^void (BOOL restart) {
            DDLogInfo(@"SEB Server connection was closed, closing Disconnecting alert.");
            dispatch_block_cancel(self->cancelableBlock);
            [modalAlert.window orderOut:self];
            [self removeAlertWindow:modalAlert.window];
            completion(restart);
        };

        cancelableBlock = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
            [modalAlert beginSheetModalForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))forceCloseConnection];
        });
        
        dispatch_time_t dispachTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC));
        dispatch_after(dispachTime, dispatch_get_main_queue(), cancelableBlock);

        if (self.startingExamFromSEBServer || self.establishingSEBServerConnection) {
            self.establishingSEBServerConnection = NO;
            self.startingExamFromSEBServer = NO;
            [self.serverController loginToExamAbortedWithCompletion:closeDisconnetingAlertCompletion];
        } else if (self.sebServerConnectionEstablished) {
            self.sebServerConnectionEstablished = NO;
            [self.serverController quitSessionWithRestart:restart completion:closeDisconnetingAlertCompletion];
        }
    } else {
        completion(restart);
    }
}


- (BOOL) quittingSession
{
    BOOL secureClientSession = NO;
    if (self.examSession) {
        secureClientSession = self.secureClientSession;
    }
    BOOL quittingSession = !_startingUp && self.examSession && secureClientSession && !_openedURL;
    DDLogInfo(@"%s: %d", __FUNCTION__, quittingSession);
    return quittingSession;
}

- (BOOL) examSession
{
    return NSUserDefaults.userDefaultsPrivate;
}

- (BOOL) secureClientSession
{
    [NSUserDefaults setUserDefaultsPrivate:NO];
    BOOL secureClientSession = [NSUserDefaults standardUserDefaults].secureSession;
    [NSUserDefaults setUserDefaultsPrivate:YES];
    return secureClientSession;
}


/// Exit SEB
///
- (void)requestedExit:(NSNotification *_Nullable)notification
{
    DDLogInfo(@"%s", __FUNCTION__);
    // Stop/Reset proctoring
    [self stopProctoringWithCompletion:^{
        DDLogDebug(@"%s Conditionally closed (optional) proctoring", __FUNCTION__);
        [self conditionallyCloseSEBServerConnectionWithRestart:NO completion:^(BOOL restart) {
            self.establishingSEBServerConnection = NO;
            DDLogDebug(@"%s Conditionally closed (optional) SEB Server connection (restart: %d)", __FUNCTION__, restart);
            [self exitSEB];
        }];
    }];
}

- (void)exitSEB
{
    DDLogInfo(@"%s", __FUNCTION__);
    quittingMyself = YES; //quit SEB without asking for confirmation or password

    if (_browserController) {
        // Empties all cookies, caches and credential stores, removes disk files, flushes in-progress
        // downloads to disk, and ensures that future requests occur on a new socket.
        [self.browserController resetAllCookiesWithCompletionHandler:^{
            DDLogInfo(@"%s All cookies have been reset, continue terminating", __FUNCTION__);
            [NSApp terminate: nil]; //quit (exit) SEB
        }];
    } else {
        DDLogInfo(@"%s Continue terminating", __FUNCTION__);
        [NSApp terminate: nil]; //quit (exit) SEB
    }
}


#pragma mark - Action and Application Delegates for Quitting SEB

// Called when SEB should be terminated
- (NSApplicationTerminateReply) applicationShouldTerminate:(NSApplication *)sender
{
	if (quittingMyself || systemPreferencesOpenedForScreenRecordingPermissions) {
        DDLogDebug(@"%s: quttingMyself = true", __FUNCTION__);
        if (_isAACEnabled && _wasAACEnabled && !_isTerminating) {
            // Don't try to switch AAC off if it didn't switch on yet
            if (@available(macOS 10.15.4, *)) {
                _isTerminating = YES; //prevent trying to switch AAC off twice

                if (self.browserController) {
                    [self.browserController closeAllBrowserWindows];
                }

                [self.assessmentModeManager endAssessmentModeWithCallback:self selector:@selector(terminateSEB) quittingToAssessmentMode:NO];
                return NSTerminateCancel;
            }
        }
		return NSTerminateNow; //SEB wants to quit, ok, so it should happen
	} else { //SEB should be terminated externally(!)
		return NSTerminateCancel; //this we can't allow, sorry...
	}
}


- (void) terminateSEB
{
    DDLogInfo(@"Terminating SEB after ending Assessment Mode");
    [self exitSEB];
}


// Called just before SEB will be terminated
- (void) applicationWillTerminate:(NSNotification *)aNotification
{
    DDLogDebug(@"%s", __FUNCTION__);

    [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];

    if (self.browserController) {
        [self.browserController closeAllBrowserWindows];
    }
    BOOL success = [self.sebFileManager removeTempDownUploadDirectory];
    DDLogInfo(@"Removing temporary down/upload directory was %@successfull.", success ? @"":@"not ");

    // If this was a secured exam, we remove it from the list of running exams,
    // otherwise it would be locked next time it is started again
    if (currentExamConfigKey) {
        [self.sebLockedViewController removeLockedExam:currentExamStartURL configKey: currentExamConfigKey];
    }
    
    if (enforceMinMacOSVersion) {
        [self applicationWillTerminateProceed];
    } else if (_forceAppFolder) {
        // Show alert that SEB is not placed in Applications folder
        NSString *applicationsDirectoryName = @"Applications";
        NSString *localizedApplicationDirectoryName = [[NSFileManager defaultManager] displayNameAtPath:NSSearchPathForDirectoriesInDomains(NSApplicationDirectory, NSLocalDomainMask, YES).lastObject];
        NSString *localizedAndInternalApplicationDirectoryName;
        if ([localizedApplicationDirectoryName isEqualToString:applicationsDirectoryName]) {
            // System language is English or the Applications folder is named identically in user's current language
            localizedAndInternalApplicationDirectoryName = applicationsDirectoryName;
        } else {
            NSBundle *preferredLanguageBundle = [NSBundle bundleWithPath:[[NSBundle mainBundle] pathForResource:[[NSLocale preferredLanguages] objectAtIndex:0] ofType:@"lproj"]];
            if (preferredLanguageBundle) {
                localizedAndInternalApplicationDirectoryName = [NSString stringWithFormat:@"'%@' ('%@')", localizedApplicationDirectoryName, applicationsDirectoryName];
            } else {
                // User selected language is one which SEB doesn't support
                localizedAndInternalApplicationDirectoryName = [NSString stringWithFormat:@"%@ ('%@')", applicationsDirectoryName, localizedApplicationDirectoryName];
                localizedApplicationDirectoryName = applicationsDirectoryName;
            }
        }
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:[NSString stringWithFormat:NSLocalizedString(@"%@ Not in %@ Folder!", @""), SEBShortAppName, localizedApplicationDirectoryName]];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"%@ has to be placed in the %@ folder in order for all features to work correctly. Move the '%@' app to your %@ folder and make sure that you don't have any other versions of %@ installed on your system. %@ will quit now.", @""), SEBShortAppName, localizedApplicationDirectoryName, SEBFullAppNameClassic, localizedAndInternalApplicationDirectoryName, SEBShortAppName, SEBShortAppName]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^terminateSEBAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            [self applicationWillTerminateProceed];
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))terminateSEBAlertOK];
    } else if (screenCapturePermissionsRequested) {
        screenCapturePermissionsRequested = NO;
        if (@available(macOS 10.15, *)) {
            NSString *accessibilityPermissionsTitleString = @"";
            NSString *accessibilityPermissionsMessageString = @"";
            if ([[NSUserDefaults standardUserDefaults] secureBoolForKey:@"org_safeexambrowser_SEB_enableScreenProctoring"]) {
                // Check if also Accessibility permissions need to be granted
                NSDictionary *options = @{(__bridge id)
                                          kAXTrustedCheckOptionPrompt : @NO};
                if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)options)) {
                    accessibilityPermissionsTitleString = accessibilityTitleString;
                    accessibilityPermissionsMessageString = [NSString stringWithFormat:@"\n\n%@", self.accessibilityMessageString];
                }
            }
            if (CGRequestScreenCaptureAccess()) {
                DDLogInfo(@"Screen capture access has been granted");
            } else {
                DDLogError(@"User has to grant screen capture access, display authorization dialog or open System Settings");
                systemPreferencesOpenedForScreenRecordingPermissions = YES;

                NSAlert *modalAlert = [self newAlert];
                [modalAlert setMessageText:[NSString stringWithFormat:@"%@%@", NSLocalizedString(@"Permissions Required for Screen Capture", @""), accessibilityPermissionsTitleString]];
                [modalAlert setInformativeText:[NSString stringWithFormat:@"%@%@", [NSString stringWithFormat:NSLocalizedString(@"For this exam session, screen capturing is required. You need to authorize Screen Recording for %@ in System Settings / Security & Privacy%@. Then restart %@ and your exam.", @""), SEBFullAppNameClassic, @"", SEBShortAppName], accessibilityPermissionsMessageString]];

                [modalAlert addButtonWithTitle:NSLocalizedString(@"Authorize", @"")];
                [modalAlert addButtonWithTitle:NSLocalizedString(@"Quit", @"")];
                [modalAlert setAlertStyle:NSAlertStyleCritical];
                void (^permissionsForProctoringHandler)(NSModalResponse) = ^void (NSModalResponse answer) {
                    [self removeAlertWindow:modalAlert.window];
                    switch(answer)
                    {
                        case NSAlertFirstButtonReturn:
                        {
                            DDLogDebug(@"User selected Authorize Screen Recording%@ in System Settings", accessibilityPermissionsTitleString.length == 0 ? @"" : @" and Accessibility");
                            [[NSWorkspace sharedWorkspace] openURL: [NSURL URLWithString:pathToSecurityPrivacyPreferences]];
                            return;
                        }
                        default:
                            DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld. Quitting SEB", (long)answer);
                        case NSAlertSecondButtonReturn:
                        {
                            DDLogDebug(@"No permissions for screen capture: Quitting");
                        }
                    }
                    [self applicationWillTerminateProceed];

                };
                [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))permissionsForProctoringHandler];
                return;
            }
        } else {
            [self applicationWillTerminateProceed];
        }

    } else if (_cmdKeyDown) {
        // Show alert that keys were hold while starting SEB
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"Holding Command Key Not Allowed!", @"")];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Holding the Command key down while starting %@ is not allowed. Restart %@ without holding any keys.", @""), SEBShortAppName, SEBShortAppName]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert setAlertStyle:NSAlertStyleCritical];
        void (^terminateSEBAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            [self applicationWillTerminateProceed];
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))terminateSEBAlertOK];
    } else {
        if ([ProcessManager sharedProcessManager].permittedApplications.count > 0) {
            // In case of permitted additional applications, we have to terminate running permitted applications (will be added in that method)
            [self terminateApplications:@[] processes:@[] starting:NO restarting:NO callback:self selector:@selector(applicationWillTerminateProceed)];
        } else {
            [self applicationWillTerminateProceed];
        }
    }
}

- (void) applicationWillTerminateProceed
{
    DDLogDebug(@"%s", __FUNCTION__);

//    [self killScreenCaptureAgent];
    BOOL success = [self.systemManager restoreScreenCapture];
    DDLogDebug(@"Success of restoring SC: %hhd", success);
    
    [self stopWindowWatcher];
    [self stopProcessWatcher];
    DDLogDebug(@"Returned after stopProcessWatcher");

    [self removeKeyPathObservers];
    DDLogDebug(@"Returned after removeKeyPathObservers");

    if (keyboardEventReturnKey != NULL) {
        DDLogDebug(@"%s CFRelease(keyboardEventReturnKey)", __FUNCTION__);
        CFRelease(keyboardEventReturnKey);
    }
    
    BOOL touchBarRestoreSuccess;
    if (_isAACEnabled) {
        touchBarRestoreSuccess = [_systemManager restoreSystemSettings];
        DDLogDebug(@"Restored system settings. Restoring TouchBar settings (if available) %@", touchBarRestoreSuccess ? @"was successfull" : @"failed");
        [self killTouchBarAgent];
    }
    
    // Restore Spotlight clipboard history setting unconditionally,
    // because the AAC mode may have changed during reconfiguration
    {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        BOOL cachedPasteboardHistory = [preferences persistedSecureBoolForKey:cachedPasteboardHistorySettingKey];
        if (cachedPasteboardHistory) {
            DDLogInfo(@"Restoring Spotlight clipboard history setting");
            [preferences setValue:[NSNumber numberWithBool:YES]
                           forKey:PasteboardHistoryDefaultsKey
                forDefaultsDomain:PasteboardHistoryDefaultsDomain];
        }
    }
    
    // Restore Live Activities from iPhone setting unconditionally,
    // because the AAC mode may have changed during reconfiguration
    {
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        BOOL cachedRemoteLiveActivities = [preferences persistedSecureBoolForKey:cachedRemoteLiveActivitiesSettingKey];
        if (cachedRemoteLiveActivities) {
            DDLogInfo(@"Restoring Live Activities from iPhone setting");
            [preferences setValue:[NSNumber numberWithBool:YES]
                           forKey:RemoteLiveActivitiesDefaultsKey
                forDefaultsDomain:RemoteLiveActivitiesDefaultsDomain];
        }
    }
    
    // Restart terminated apps
    DDLogInfo(@"These processes were terminated by SEB during this session: %@", _terminatedProcessesExecutableURLs);
    
    for (NSURL *executableURL in [_terminatedProcessesExecutableURLs copy]) {
        
//        NSArray *taskArguments = [NSArray arrayWithObjects:@"", nil];
        
        if ([executableURL.pathExtension isEqualToString:@"app"] &&
            ![executableURL.path.lastPathComponent isEqualToString:PasswordsMenuBarExtraApp] &&
            ![executableURL.path.lastPathComponent isEqualToString:VoiceOverApp]) {
            NSError *error;
            DDLogInfo(@"Trying to restart terminated process with bundle URL %@", executableURL.path);
            [[NSWorkspace sharedWorkspace] launchApplicationAtURL:executableURL options:NSWorkspaceLaunchDefault configuration:@{} error:&error];
            if (error) {
                DDLogError(@"Error %@", error);
            }
//        } else {
//            // Allocate and initialize a new NSTask
//            NSTask *task = [NSTask new];
//            
//            // Tell the NSTask what the path is to the binary it should launch
//            //        NSString *path = [executableURL.path stringByReplacingOccurrencesOfString:@" " withString:@"\\ "];
//            [task setLaunchPath:executableURL.path];
//            
//            [task setArguments:taskArguments];
//            
//            // Launch the process asynchronously
//            @try {
//                DDLogInfo(@"Trying to restart terminated process %@", executableURL.path);
//                [task launch];
//            }
//            @catch (NSException* error) {
//                DDLogError(@"Error %@.  Make sure you have a valid path and arguments.", error);
//            }
        }
    }
    
    runningAppsWhileTerminating = [[NSWorkspace sharedWorkspace] runningApplications];
    NSRunningApplication *iterApp;
    for (iterApp in runningAppsWhileTerminating)
    {
        NSString *appBundleID = [iterApp valueForKey:@"bundleIdentifier"];
        if ([visibleApps indexOfObject:appBundleID] != NSNotFound) {
            [iterApp unhide]; //unhide the originally visible application
        }
    }
    [self clearPasteboardCopyingBrowserExamKey];
    
	// Clear the current Browser Exam Key
    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    [preferences setSecureObject:[NSData data] forKey:@"org_safeexambrowser_currentData"];

	// Clear the browser cache in ~/Library/Caches/org.safeexambrowser.SEB.Safe-Exam-Browser/
	NSURLCache *cache = [NSURLCache sharedURLCache];
	[cache removeAllCachedResponses];
    
	// Allow display and system to sleep again
	//IOReturn success = IOPMAssertionRelease(assertionID1);
	IOPMAssertionRelease(assertionID1);
	/*// Allow system to sleep again
	success = IOPMAssertionRelease(assertionID2);*/
    
    // Display alert in case TouchBar mode AppControl was active
    // before SEB was started as this mode cannot be automatically restored
    // and open System Preferences / Keyboard to allow user to restore
    // TouchBar mode manually
    if (_touchBarDetected && !touchBarRestoreSuccess) {
        [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
        NSAlert *modalAlert = [self newAlert];
        [modalAlert setMessageText:NSLocalizedString(@"Cannot Restore Touch Bar Mode",nil)];
        [modalAlert setInformativeText:[NSString stringWithFormat:NSLocalizedString(@"Before running %@, you had the Touch Bar mode 'App Controls' set. %@ cannot restore this setting automatically. You either have to restart your Mac or change the setting manually in System Settings / Keyboard / 'Touch Bar shows'. %@ will open this System Settings tab for you.", @""), SEBShortAppName, SEBShortAppName, SEBShortAppName]];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"OK", @"")];
        [modalAlert addButtonWithTitle:NSLocalizedString(@"Cancel", @"")];
        [modalAlert setAlertStyle:NSAlertStyleWarning];
        DDLogInfo(@"Cannot Restore Touch Bar Mode 'App Controls'");
        void (^cannotRestoreTouchBarAlertOK)(NSModalResponse) = ^void (NSModalResponse answer) {
            [self removeAlertWindow:modalAlert.window];
            switch(answer)
            {
                case NSAlertFirstButtonReturn:
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:pathToKeyboardPreferences isDirectory:NO]];
                    DDLogInfo(@"User selected to open System Settings / Keyboard / 'Touch Bar shows'");
                    break;
                default:
                    DDLogError(@"Alert was dismissed by the system with NSModalResponse %ld.", (long)answer);
                case NSAlertSecondButtonReturn:
                    DDLogInfo(@"Exiting SEB without opening System Settings / Keyboard / 'Touch Bar shows'");
            }
            DDLogInfo(@"---------- EXITING SEB - ENDING SESSION -------------");
            return;
        };
        [self runModalAlert:modalAlert conditionallyForWindow:self.browserController.mainBrowserWindow completionHandler:(void (^)(NSModalResponse answer))cannotRestoreTouchBarAlertOK];
    } else {
        DDLogInfo(@"---------- EXITING SEB - ENDING SESSION -------------");
    }
}


// Called when currentPresentationOptions change
// Called when "isActive" propery of [NSRunningApplication currentApplication] changes

- (void) observeValueForKeyPath:(NSString *)keyPath
					  ofObject:id
                        change:(NSDictionary *)change
                       context:(void *)context
{
    DDLogVerbose(@"Value for key path %@ changed: %@", keyPath, change);
    
    // If the startKioskMode method changed presentation options, then we don't do nothing here
    if (_isAACEnabled == NO && _wasAACEnabled == NO && [keyPath isEqualToString:@"currentSystemPresentationOptions"]) {
        if ([[MyGlobals sharedMyGlobals] startKioskChangedPresentationOptions]) {
            [[MyGlobals sharedMyGlobals] setStartKioskChangedPresentationOptions:NO];
            return;
        }
        // Current Presentation Options changed, so make SEB active and reset them
        NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
        BOOL allowSwitchToThirdPartyApps = ![preferences secureBoolForKey:@"org_safeexambrowser_elevateWindowLevels"];
        if (!allowSwitchToThirdPartyApps && !self.settingsOpen && !launchedApplication && !fontRegistryUIAgentRunning) {
            // If third party Apps are not allowed, we switch back to SEB
            DDLogInfo(@"Switched back to SEB after currentSystemPresentationOptions changed!");
            [[NSRunningApplication currentApplication] activateWithOptions:(NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps)];
            
            [self regainActiveStatus:nil];
        }
    } else if (_isAACEnabled == NO && _wasAACEnabled == NO && [keyPath isEqualToString:@"isActive"]) {
        DDLogWarn(@"isActive property of SEB changed!");
        [self regainActiveStatus:nil];
    } else if ([keyPath isEqualToString:@"runningApplications"]) {
        NSArray *startedProcesses = [change objectForKey:@"new"];
        if (startedProcesses.count > 0) {
            NSArray *prohibitedApplications = [ProcessManager sharedProcessManager].prohibitedApplications;
            
            for (NSRunningApplication *startedApplication in startedProcesses) {
                
                NSString *name = startedApplication.localizedName ?: @"(unknown)";
                NSString *bundleID = startedApplication.bundleIdentifier ?: @"(no bundle ID)";
                if ([bundleID isEqualToString:WebKitNetworkingProcessBundleID] ||
                     [bundleID isEqualToString:WebKitContentProcessBundleID] ||
                     [bundleID isEqualToString:UniversalControlBundleID]) {
                    DDLogVerbose(@"Started application %@ with bundle ID: %@", name, bundleID);
                } else {
                    NSString *appKey = [NSString stringWithFormat:@"%@|%@", name, bundleID];
                    NSDate *now = [NSDate date];
                    NSDate *lastStart = _loggedStartedAppTimestamps[appKey];
                    if (!lastStart || [now timeIntervalSinceDate:lastStart] >= 0.5) {
                        DDLogInfo(@"Started application %@ with bundle ID: %@", name, bundleID);
                    } else {
                        DDLogDebug(@"Started application %@ with bundle ID: %@", name, bundleID);
                    }
                    _loggedStartedAppTimestamps[appKey] = now;
                }
                
                // Check for running Open and Save Panel Service
                if (!allowOpenAndSavePanel && _isAACEnabled && !self.settingsOpen && bundleID &&
                    [bundleID isEqualToString:openAndSavePanelServiceBundleID]) {
                    [self killApplication:startedApplication];
                }
                
                // Check for Share Sheet UI
                if (!allowShareSheet && _isAACEnabled && !self.settingsOpen && bundleID &&
                    [bundleID isEqualToString:shareSheetBundleID]) {
                    [self killApplication:startedApplication];
                }
                
                // Check if VoiceOver is disabled
                if (voiceOverDisabled &&
                    [bundleID isEqualToString:VoiceOverBundleID]) {
                    DDLogVerbose(@"VoiceOver is disabled in settings, terminating its process.");
                    [self killApplication:startedApplication];
                }
                
                // While in AAC, check if Dictation was started and it is disabled
                if ((_isAACEnabled ||
                    !allowDictation ) &&
                    [bundleID isEqualToString:DictationProcessBundleID]) {
                    DDLogDebug(@"Dictation is disabled in settings or running in AAC, terminating its process.");
                    [self killApplication:startedApplication];
                }
                
                NSPredicate *processFilter = [NSPredicate predicateWithFormat:@"%@ LIKE self", bundleID];
                
                NSArray *matchingProhibitedApplications = [prohibitedApplications filteredArrayUsingPredicate:processFilter];
                if (matchingProhibitedApplications.count != 0) {
                    if ([bundleID isEqualToString:WebKitNetworkingProcessBundleID]) {
                        pid_t processPID = startedApplication.processIdentifier;
                        typedef pid_t (*pidResolver)(pid_t pid);
                        pidResolver resolver = dlsym(RTLD_NEXT, "responsibility_get_pid_responsible_for_pid");
                        pid_t trueParentPid = resolver(processPID);
                        DDLogVerbose(@"PID: %d - Bundle ID: %@ - True Parent PID: %d", processPID, bundleID, trueParentPid);
                        if (trueParentPid == sebPID) {
                            DDLogDebug(@"Not terminating instance of WebKit networking process started by SEB");
                            return;
                        }
                    }
                    [self killApplication:startedApplication];
                }
            }
        } else {
            NSArray *terminatedProcesses = [change objectForKey:@"old"];
            if (terminatedProcesses.count > 0 && _processListViewController != nil) {
                [_processListViewController didTerminateRunningApplications:terminatedProcesses];
            }
        }
    }
}


- (void)closeProcessListWindow
{
    _runningProcessesListWindowController.window.delegate = nil;
    [_runningProcessesListWindowController close];
    _processListViewController = nil;
}

- (void)closeProcessListWindowWithCallback:(id)callback selector:(SEL)selector
{
    DDLogDebug(@"%s callback: %@ selector: %@", __FUNCTION__, callback, NSStringFromSelector(selector));
    BOOL starting = self.processListViewController.starting;
    BOOL restarting = self.processListViewController.restarting;
    [self closeProcessListWindow];
    // Continue to initializing SEB and then starting the exam session
    [self conditionallyContinueAfterTerminatingAppsWithCallback:callback restarting:restarting selector:selector starting:starting];
}


- (NSURL *) getTempDownUploadDirectory
{
    return [self.sebFileManager getTempDownUploadDirectoryWithConfigKey:self.configKey];
}

- (BOOL) removeTempDownUploadDirectory
{
    return [self.sebFileManager removeTempDownUploadDirectory];
}


@end
