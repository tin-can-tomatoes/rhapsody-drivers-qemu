#
# QEMUES1370 driver bundle (top level, driver.make).
# Build inside Rhapsody 5.6 / Mac OS X Server 1.x with the 1.0 developer tools:
#     cd QEMUES1370.drvproj && gnumake
# Product: QEMUES1370.config (in the build directory chosen by pb_makefiles).
#

NAME = QEMUES1370

PROJECTVERSION = 1.0
PROJECT_TYPE = Driver
LANGUAGE = English

GLOBAL_RESOURCES = Default.table

LOCAL_RESOURCES = Localizable.strings

TOOLS = QEMUES1370.lksproj

OTHERSRCS = Makefile.preamble Makefile Makefile.postamble

MAKEFILEDIR = $(MAKEFILEPATH)/pb_makefiles
CODE_GEN_STYLE = DYNAMIC
MAKEFILE = driver.make
NEXTSTEP_INSTALLDIR = $(NEXT_ROOT)/private/Drivers
LIBS =
DEBUG_LIBS = $(LIBS)
PROF_LIBS = $(LIBS)
BUNDLE_EXTENSION = config

NEXTSTEP_OBJCPLUS_COMPILER = /usr/bin/cc

include $(MAKEFILEDIR)/platform.make

-include Makefile.preamble

include $(MAKEFILEDIR)/$(MAKEFILE)

-include Makefile.postamble

-include Makefile.dependencies
