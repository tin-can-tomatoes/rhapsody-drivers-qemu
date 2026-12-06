#
# QEMUES1370 kernel server (kernelserver.make): produces QEMUES1370_reloc.
#

NAME = QEMUES1370

PROJECTVERSION = 1.0
PROJECT_TYPE = Kernel Server
LANGUAGE = English

CLASSES = QEMUES1370.m
CFILES = es1370_hw.c
HFILES = QEMUES1370.h es1370_hw.h

OTHERSRCS = Makefile.preamble Makefile Makefile.postamble Load_Commands.sect compat

MAKEFILEDIR = $(MAKEFILEPATH)/pb_makefiles
CODE_GEN_STYLE = DYNAMIC
MAKEFILE = kernelserver.make
LIBS =
DEBUG_LIBS = $(LIBS)
PROF_LIBS = $(LIBS)

NEXTSTEP_PB_CFLAGS =
NEXTSTEP_OBJCPLUS_COMPILER = /usr/bin/cc

include $(MAKEFILEDIR)/platform.make

-include Makefile.preamble

include $(MAKEFILEDIR)/$(MAKEFILE)

-include Makefile.postamble

-include Makefile.dependencies
