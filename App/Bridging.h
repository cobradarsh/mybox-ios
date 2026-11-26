// The Go torrent engine (engine/cexport.go), linked in as libmbengine.a.
#pragma once

// Starts the engine with its data in dir; returns its HTTP port on 127.0.0.1, or -1.
int MBEngineStart(char *dir);
