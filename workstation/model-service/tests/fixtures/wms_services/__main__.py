# Stand-in for workstation/wms_services/__main__.py. The installer tests copy
# this folder with -ServicesSource, because CI mounts only
# workstation/model-service. Nothing runs it: the tests fake the interpreter.
from cli import main

main()
