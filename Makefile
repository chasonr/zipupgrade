OFILES = \
zipupgrade.o \
zipfile.o \
implode.o \
reduce.o \
shrink.o \
filedata.o

EXE = zipupgrade

DC = gdc
DFLAGS = -Wall -O2

.SUFFIXES: .d .o

.d.o:
	$(DC) -c $(DFLAGS) -o $@ $<

$(EXE) : $(OFILES)
	$(DC) -o $(EXE) $(OFILES)

zipupgrade.o : zipupgrade.d

zipfile.o : zipfile.d

implode.o : implode.d

reduce.o : reduce.d

shrink.o : shrink.d

filedata.o : filedata.d

clean:
	rm -f *.o $(EXE)
