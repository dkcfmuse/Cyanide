//
//  dakoubar.h
//  DakouBar (大口浮条): SpringBoard RemoteCall overlay pill showing
//  FPS / time / network traffic. Host-side sampling, remote overlay window.
//  Part of a Cyanide fork; Cyanide is AGPL-3.0, this file is distributed
//  under the same license. Author: 大口吃饭 (Douyin @大口吃饭网络).
//

#ifndef dakoubar_h
#define dakoubar_h

#import <stdbool.h>

// One-shot apply: opens its own SpringBoard RemoteCall session.
bool dakoubar_apply(bool showFPS, bool showTime, bool showNet);
// Apply inside an already-open SpringBoard RemoteCall session (live loop).
bool dakoubar_apply_in_session(bool showFPS, bool showTime, bool showNet);
// Hide + detach the overlay. Call inside an open session.
bool dakoubar_stop_in_session(void);
// Drop cached remote pointers after the session/SpringBoard dies.
void dakoubar_forget_remote_state(void);

#endif
