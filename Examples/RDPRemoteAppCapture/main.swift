import Foundation

// Lines as they come, also into a file or pipe.
setvbuf(stdout, nil, _IOLBF, 0)
exit(RemoteAppCaptureTool().run(CommandLine.arguments))
