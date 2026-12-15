package main

import (
	"fmt"
	"runtime"
)

func main() { fmt.Printf("package main\nconst generator = %q\n", runtime.GOARCH) }
