"""Run a service: python -B -I <path>/workstation/wms_services/__main__.py --service ...

Python's -I flag leaves this script's folder off sys.path, so the folder that
holds workstation/ goes first, and the package imports as workstation.wms_services.
"""

if __name__ == "__main__":
    import os
    import sys

    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

    from workstation.wms_services import cli

    sys.exit(cli.main(sys.argv[1:]))
