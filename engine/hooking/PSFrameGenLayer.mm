#include "PSFrameGenLayer.h"

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>

#include <atomic>

#include "PSDiagnostics.h"
#include "PSFrameGenPresent.h"
#include "PSHooking.h"

namespace {

struct Shape {
   CGSize drawable_size = CGSizeZero;
   MTLPixelFormat pixel_format = MTLPixelFormatInvalid;
};

bool same_shape(const Shape &a, const Shape &b) {
   return CGSizeEqualToSize(a.drawable_size, b.drawable_size) && a.pixel_format == b.pixel_format;
}

os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
NSWindow *g_window = nil;
CAMetalLayer *g_layer = nil;
__weak CAMetalLayer *g_covered = nil;
Shape g_shape;
bool g_shown = false;
IMP g_next_drawable = NULL;
IMP g_present_after = NULL;
uint32_t g_ready_calls = 0;

// A slot is held from its frame until the window has a drawable for the frame's copy, which can
// be two game frames later; with three, about one frame in a hundred found none free.
constexpr int kSlotCount = 4;

struct Slot {
   id<MTLTexture> generated = nil;
   id<MTLTexture> frame = nil;
   bool busy = false;
};

os_unfair_lock g_slots_lock = OS_UNFAIR_LOCK_INIT;
Slot g_slots[kSlotCount];

// Each pair stays on screen for whole refreshes, so a game frame that came early leaves the
// presenter a frame behind for good. A frame that finds the next one already waiting shows
// without its generated image, which takes the presenter back to the newest frame.
std::atomic<int> g_submitted_waiting{0};

// The window is placed again this often, in presents, in case the game's window was resized.
constexpr uint32_t kReadyCallsPerPlacement = 30;

// One main-thread change of each kind at a time; a request while one is on its way waits.
std::atomic<bool> g_setting_up{false};
std::atomic<bool> g_placing{false};
std::atomic<bool> g_showing{false};
std::atomic<bool> g_hiding{false};

NSView *view_of(CALayer *layer) {
   for (CALayer *candidate = layer; candidate != nil; candidate = candidate.superlayer) {
      id delegate = candidate.delegate;

      if ([delegate isKindOfClass:[NSView class]]) {
         return (NSView *)delegate;
      }
   }

   return nil;
}

// The game's layer on screen, in screen coordinates. Main thread only.
NSRect screen_rect_of(CAMetalLayer *game_layer, NSView *view) {
   NSRect in_view = NSRectFromCGRect([view.layer convertRect:game_layer.bounds fromLayer:game_layer]);
   NSRect in_window = [view convertRect:in_view toView:nil];

   return [view.window convertRectToScreen:in_window];
}

// Main thread only.
void place_over(CAMetalLayer *game_layer) {
   NSView *view = view_of(game_layer);
   NSWindow *parent = view.window;

   os_unfair_lock_lock(&g_lock);
   NSWindow *window = g_window;
   os_unfair_lock_unlock(&g_lock);

   if (window == nil || parent == nil) {
      return;
   }

   NSRect wanted = screen_rect_of(game_layer, view);

   if (!NSEqualRects(window.frame, wanted)) {
      [window setFrame:wanted display:NO];
   }

   if (window.parentWindow != parent && g_shown) {
      [window.parentWindow removeChildWindow:window];
      [parent addChildWindow:window ordered:NSWindowAbove];
   }
}

void set_shown_on_main(bool shown) {
   std::atomic<bool> &pending = shown ? g_showing : g_hiding;

   if (pending.exchange(true)) {
      return;
   }

   dispatch_async(dispatch_get_main_queue(), ^{
      os_unfair_lock_lock(&g_lock);
      NSWindow *window = g_window;
      CAMetalLayer *covered = g_covered;
      os_unfair_lock_unlock(&g_lock);

      NSWindow *parent = covered != nil ? view_of(covered).window : nil;

      if (window != nil && parent != nil && shown) {
         [parent addChildWindow:window ordered:NSWindowAbove];
      } else if (window != nil && !shown) {
         [window.parentWindow removeChildWindow:window];
         [window orderOut:nil];
      }

      os_unfair_lock_lock(&g_lock);
      g_shown = window != nil && shown;
      os_unfair_lock_unlock(&g_lock);

      pending.store(false);
   });
}

bool fits(id<MTLTexture> texture, id<MTLTexture> like) {
   return texture != nil && texture.width == like.width && texture.height == like.height
      && texture.pixelFormat == like.pixelFormat && texture.device == like.device;
}

id<MTLTexture> make_slot_texture(id<MTLTexture> like) {
   MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat
                                                                                         width:like.width
                                                                                        height:like.height
                                                                                     mipmapped:NO];
   descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
   descriptor.storageMode = MTLStorageModePrivate;

   return [like.device newTextureWithDescriptor:descriptor];
}

void free_slot(int index) {
   os_unfair_lock_lock(&g_slots_lock);
   g_slots[index].busy = false;
   os_unfair_lock_unlock(&g_slots_lock);
}

dispatch_queue_t presenter_queue(void) {
   static dispatch_queue_t queue = dispatch_queue_create(
      "PrismShade frame generation presenter",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));

   return queue;
}

id<CAMetalDrawable> next_drawable_of(CAMetalLayer *layer) {
   id (*next_drawable)(id, SEL) = (id (*)(id, SEL))g_next_drawable;

   return next_drawable(layer, @selector(nextDrawable));
}

// On the presenter queue: copies one image into a drawable of the window and presents it once the
// copy is scheduled, as presentDrawable: does, without passing through PrismShade's present hooks.
bool present_image(CAMetalLayer *layer, id<MTLCommandQueue> queue, id<MTLTexture> image, bool generated,
                   double hold_seconds, void (^completed)(void)) {
   id<CAMetalDrawable> drawable = next_drawable_of(layer);
   id<MTLCommandBuffer> command_buffer = drawable != nil && fits(drawable.texture, image) ? [queue commandBuffer] : nil;

   if (command_buffer == nil) {
      return false;
   }

   ps_hooking_mark_overlay_command_buffer((__bridge void *)command_buffer);

   id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
   [blit copyFromTexture:image toTexture:drawable.texture];
   [blit endEncoding];

   void (*present_after)(id, SEL, CFTimeInterval) = (void (*)(id, SEL, CFTimeInterval))g_present_after;

   [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
      ps_frame_gen_present_on_screen(generated, presented.presentedTime);
   }];
   [command_buffer addScheduledHandler:^(id<MTLCommandBuffer>) {
      present_after(drawable, @selector(presentAfterMinimumDuration:), hold_seconds);
   }];

   if (completed != nil) {
      [command_buffer addCompletedHandler:^(id<MTLCommandBuffer>) {
         completed();
      }];
   }

   [command_buffer commit];

   return true;
}

}  // namespace

void ps_frame_gen_layer_set_originals(IMP next_drawable, IMP present_after) {
   g_next_drawable = next_drawable;
   g_present_after = present_after;
}

bool ps_frame_gen_layer_ready(CAMetalLayer *game_layer) {
   if (game_layer == nil || g_next_drawable == NULL) {
      return false;
   }

   Shape wanted;

   wanted.drawable_size = game_layer.drawableSize;
   wanted.pixel_format = game_layer.pixelFormat;

   os_unfair_lock_lock(&g_lock);
   bool ready = g_layer != nil && g_covered == game_layer && same_shape(g_shape, wanted);
   bool placement_due = ready && ++g_ready_calls % kReadyCallsPerPlacement == 0;
   os_unfair_lock_unlock(&g_lock);

   if (placement_due && !g_placing.exchange(true)) {
      dispatch_async(dispatch_get_main_queue(), ^{
         place_over(game_layer);
         g_placing.store(false);
      });
   }

   if (ready || g_setting_up.exchange(true)) {
      return ready;
   }

   dispatch_async(dispatch_get_main_queue(), ^{
      NSView *view = view_of(game_layer);
      NSWindow *parent = view.window;

      if (parent == nil) {
         ps_diag_write("/tmp/prismshade_scene.txt", "FRAMEGEN no window found for the game's layer");
         g_setting_up.store(false);

         return;
      }

      os_unfair_lock_lock(&g_lock);
      NSWindow *window = g_window;
      CAMetalLayer *layer = g_layer;
      os_unfair_lock_unlock(&g_lock);

      bool is_new = window == nil;

      if (is_new) {
         window = [[NSWindow alloc] initWithContentRect:screen_rect_of(game_layer, view)
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
         window.releasedWhenClosed = NO;
         window.opaque = NO;
         window.backgroundColor = NSColor.clearColor;
         window.hasShadow = NO;
         window.ignoresMouseEvents = YES;
         window.animationBehavior = NSWindowAnimationBehaviorNone;
         window.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorIgnoresCycle;

         layer = [CAMetalLayer layer];
         layer.opaque = YES;
         layer.framebufferOnly = NO;
         layer.maximumDrawableCount = 3;
         layer.allowsNextDrawableTimeout = YES;

         NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 1.0, 1.0)];
         content.layer = layer;
         content.wantsLayer = YES;
         window.contentView = content;
      }

      layer.device = game_layer.device;
      layer.pixelFormat = wanted.pixel_format;
      layer.colorspace = game_layer.colorspace;
      layer.displaySyncEnabled = game_layer.displaySyncEnabled;
      layer.contentsScale = game_layer.contentsScale;
      layer.drawableSize = wanted.drawable_size;

      os_unfair_lock_lock(&g_lock);
      g_window = window;
      g_layer = layer;
      g_covered = game_layer;
      g_shape = wanted;
      os_unfair_lock_unlock(&g_lock);

      place_over(game_layer);

      NSRect frame = window.frame;
      char line[220];
      snprintf(line, sizeof(line), "FRAMEGEN window %s %.0fx%.0f format=%lu at %.0f,%.0f %.0fx%.0f points",
               is_new ? "made" : "set up again", wanted.drawable_size.width, wanted.drawable_size.height,
               (unsigned long)wanted.pixel_format, frame.origin.x, frame.origin.y, frame.size.width,
               frame.size.height);
      ps_diag_write("/tmp/prismshade_scene.txt", line);

      g_setting_up.store(false);
   });

   return false;
}

bool ps_frame_gen_layer_take_slot(id<MTLTexture> like, PSFrameGenLayerSlot *slot) {
   os_unfair_lock_lock(&g_slots_lock);

   int found = -1;

   for (int index = 0; index < kSlotCount && found < 0; ++index) {
      found = g_slots[index].busy ? -1 : index;
   }

   if (found >= 0) {
      g_slots[found].busy = true;
   }

   Slot current = found >= 0 ? g_slots[found] : Slot();
   os_unfair_lock_unlock(&g_slots_lock);

   if (found < 0) {
      return false;
   }

   // Made again only when the game's frame changed size or format.
   if (!fits(current.generated, like) || !fits(current.frame, like)) {
      current.generated = make_slot_texture(like);
      current.frame = make_slot_texture(like);

      os_unfair_lock_lock(&g_slots_lock);
      g_slots[found].generated = current.generated;
      g_slots[found].frame = current.frame;
      os_unfair_lock_unlock(&g_slots_lock);
   }

   if (current.generated == nil || current.frame == nil) {
      free_slot(found);

      return false;
   }

   slot->generated = current.generated;
   slot->frame = current.frame;
   slot->index = found;

   return true;
}

void ps_frame_gen_layer_give_back(const PSFrameGenLayerSlot &slot) {
   if (slot.index >= 0) {
      free_slot(slot.index);
   }
}

void ps_frame_gen_layer_submit(const PSFrameGenLayerSlot &slot, id<MTLCommandQueue> queue, bool has_generated,
                               double hold_seconds) {
   if (slot.index < 0) {
      return;
   }

   PSFrameGenLayerSlot submitted = slot;

   g_submitted_waiting.fetch_add(1);

   dispatch_async(presenter_queue(), ^{
      bool newer_waiting = g_submitted_waiting.fetch_sub(1) > 1;

      os_unfair_lock_lock(&g_lock);
      CAMetalLayer *layer = g_layer;
      bool shown = g_shown;
      os_unfair_lock_unlock(&g_lock);

      bool can_present = layer != nil && queue != nil && g_next_drawable != NULL && g_present_after != NULL;
      int index = submitted.index;
      void (^release)(void) = ^{
         free_slot(index);
      };

      if (!can_present) {
         release();

         return;
      }

      bool shows_generated = has_generated && !newer_waiting;
      double hold = shows_generated ? hold_seconds : 0.0;
      bool generated_presented = shows_generated
         && present_image(layer, queue, submitted.generated, true, hold, nil);
      bool frame_presented = present_image(layer, queue, submitted.frame, false, hold, release);

      if (!frame_presented) {
         release();
      }

      if (has_generated) {
         const char *problem = newer_waiting ? "its window was catching up"
            : generated_presented             ? nullptr
                                              : "its window had no drawable";

         ps_frame_gen_present_shown(problem);
      }

      if (frame_presented && !shown) {
         set_shown_on_main(true);
      }
   });
}

void ps_frame_gen_layer_hide(void) {
   os_unfair_lock_lock(&g_lock);
   bool shown = g_shown;
   os_unfair_lock_unlock(&g_lock);

   if (shown || g_showing.load()) {
      set_shown_on_main(false);
   }
}
