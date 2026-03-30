//
//  ViewController.m
//  Text Test
//
//  Created by Kyle Cronin on 3/29/26.
//  Copyright © 2026 Kyle Cronin. All rights reserved.
//

#import "ViewController.h"

@implementation ViewController

- (void)loadView {
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 480, 270)];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame:self.view.bounds];
    scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scrollView.hasVerticalScroller = YES;
    scrollView.hasHorizontalScroller = NO;

    NSTextView *textView = [[NSTextView alloc] initWithFrame:scrollView.bounds];
    textView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    textView.minSize = NSMakeSize(0, scrollView.bounds.size.height);
    textView.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    textView.verticallyResizable = YES;
    textView.horizontallyResizable = NO;
    textView.textContainer.containerSize = NSMakeSize(scrollView.bounds.size.width, CGFLOAT_MAX);
    textView.textContainer.widthTracksTextView = YES;

    scrollView.documentView = textView;
    [self.view addSubview:scrollView];
}

@end
