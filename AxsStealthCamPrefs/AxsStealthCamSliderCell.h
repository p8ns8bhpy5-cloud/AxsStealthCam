#pragma once

#import <Preferences/PSTableCell.h>
#import <Preferences/PSSpecifier.h>
#include <math.h>

@protocol AxsStealthCamSliderCellHandler <NSObject>
- (double)axs_stealthcam_sliderValueForSpecifier:(PSSpecifier *)specifier;
- (void)axs_stealthcam_setSliderValue:(double)value specifier:(PSSpecifier *)specifier;
@end

@interface AxsStealthCamSliderCell : PSTableCell
@property (nonatomic, weak) id<AxsStealthCamSliderCellHandler> handler;
- (void)axs_stealthcam_reloadState;
@end
