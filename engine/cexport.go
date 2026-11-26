package main

/*
#include <stdlib.h>
*/
import "C"

// MBEngineStart starts the torrent engine with its data in dir and returns the HTTP port on 127.0.0.1,
// or -1 when it could not start.
//
//export MBEngineStart
func MBEngineStart(dir *C.char) C.int {
	port, err := Start(C.GoString(dir), "127.0.0.1:0")
	if err != nil {
		return -1
	}
	return C.int(port)
}

func main() {}
