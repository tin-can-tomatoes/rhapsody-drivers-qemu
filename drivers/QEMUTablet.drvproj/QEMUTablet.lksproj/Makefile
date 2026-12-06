#
# QEMUTablet kernel server (kernelserver.make): produces QEMUTablet_reloc.
#

NAME = QEMUTablet

PROJECTVERSION = 1.0
PROJECT_TYPE = Kernel Server
LANGUAGE = English

CLASSES = QEMUTablet.m
CFILES = virtio_pci.c dt_dump.c
HFILES = QEMUTablet.h virtio_pci.h dt_dump.h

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
