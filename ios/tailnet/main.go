package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"strconv"
	"unsafe"
)

// What the app calls. See tailnet.h.

var node Node

func main() {}

//export TailnetStart
func TailnetStart(dir, name, control *C.char) {
	node.Start(C.GoString(dir), C.GoString(name), C.GoString(control))
}

//export TailnetState
func TailnetState() *C.char {
	text, _ := json.Marshal(node.State())
	return C.CString(string(text))
}

//export TailnetProxy
func TailnetProxy() *C.char {
	port, password, err := node.Proxy()
	if err != nil {
		return nil
	}
	return C.CString(strconv.Itoa(port) + " " + password)
}

//export TailnetMoved
func TailnetMoved(network *C.char) { node.Moved(C.GoString(network)) }

//export TailnetStop
func TailnetStop() { node.Stop() }

//export TailnetSignOut
func TailnetSignOut() { node.SignOut() }

//export TailnetFree
func TailnetFree(text *C.char) { C.free(unsafe.Pointer(text)) }
