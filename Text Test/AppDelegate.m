//
//  AppDelegate.m
//  Text Test
//
//  Created by Kyle Cronin on 3/29/26.
//  Copyright © 2026 Kyle Cronin. All rights reserved.
//

#import "AppDelegate.h"
#import "ViewController.h"

@interface AppDelegate ()

@property (strong) NSWindow *window;
@property (strong) ViewController *viewController;

@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification {
    NSUInteger styleMask = NSTitledWindowMask | NSClosableWindowMask |
                           NSMiniaturizableWindowMask | NSResizableWindowMask;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 350, 450)
                                              styleMask:styleMask
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [self.window setTitle:@"Text Test"];
    [self.window setMinSize:NSMakeSize(300, 500)];
    [self.window center];
    [self.window setFrameAutosaveName:@"TextTestMainWindow"];

    self.viewController = [[ViewController alloc] init];
    self.viewController.view.frame = ((NSView *)self.window.contentView).bounds;
    self.viewController.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.window.contentView addSubview:self.viewController.view];

    [self.window makeKeyAndOrderFront:nil];
}

- (void)applicationWillTerminate:(NSNotification *)aNotification {
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

@end
