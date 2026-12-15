package main

import (
	"fmt"
	"runtime"
)

func main() { fmt.Println("generated on", generator, "for", runtime.GOARCH) }
