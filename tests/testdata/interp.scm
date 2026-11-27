jadeVersionNumber "25.0.01";
schemaDefinition
InterpSchema subschemaOf RootSchema completeDefinition;
localeDefinitions
	5129 "English (New Zealand)" schemaDefaultLocale;
typeHeaders
	InterpSchema subclassOf RootSchemaApp transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
	Controllers subclassOf Object;
	ModelController subclassOf Controllers;
	Items subclassOf Object;
	Widget subclassOf Items;
	Gadget subclassOf Items;
	ContentByID subclassOf MemberKeyDictionary loadFactor = 66;
	Gadgets subclassOf MemberKeyDictionary loadFactor = 66;
	GadgetKeys subclassOf MemberKeyDictionary loadFactor = 66;
	Parts subclassOf Array;
	Array subclassOf Object;
membershipDefinitions
	ContentByID of Widget;
	Gadgets of Gadget;
	GadgetKeys of Gadget;
	Parts of Gadget;
typeDefinitions
	RootSchemaApp completeDefinition
	(
	)
	InterpSchema completeDefinition
	(
	)
	Controllers completeDefinition
	(
	)
	ModelController completeDefinition
	(
	referenceDefinitions
		contentByID:                   ContentByID   explicitInverse;
	)
	Widget completeDefinition
	(
	constantDefinitions
		BandLow:                      Integer = 10;
		BandHigh:                     Integer = 20;
		KindA:                         StringUtf8 = "a";
		KindB:                         StringUtf8 = "b";
	attributeDefinitions
		id:                            StringUtf8[30];
		kind:                          StringUtf8[30];
		score:                         Integer;
	referenceDefinitions
		myController:                  ModelController   explicitEmbeddedInverse, protected;
		allGadgets:                    Gadgets   explicitInverse;
		gadgetsByKey:                  GadgetKeys   explicitInverse;
		allActive:                     Gadgets  where Gadget::isActive explicitInverse;
		parts:                         Parts;
	jadeMethodDefinitions
		init(
			setId: StringUtf8;
			setKind: StringUtf8;
			setScore: Integer) updating;
		describe(): StringUtf8;
		bump(
			by: Integer) updating;
		gadgetCount(): Integer;
		restSemantics(): StringUtf8;
		countActive(): Integer;
		labelCount(
			lbl: StringUtf8): Integer;
		toggleGadget(
			g: Gadget): Boolean updating;
		gadgetByLabel(
			lbl: StringUtf8): StringUtf8;
		switchKind(): StringUtf8;
		rangeSum(): Integer;
		addPart(
			g: Gadget) updating;
		partCount(): Integer;
		firstPartLabel(): StringUtf8;
		partAt(
			i: Integer): StringUtf8;
		hasPart(
			g: Gadget): Boolean;
		clearParts() updating;
		countActiveParts(): Integer;
		classify(
			n: Integer): StringUtf8;
		frameworkNative(path: String): String;
		hoistedVars(): String;
		regexGate(
			code: String): String;
	)
	Gadget completeDefinition
	(
	attributeDefinitions
		label:                         StringUtf8;
		active:                        Boolean;
		rank:                          Integer;
	referenceDefinitions
		myWidget:                      Widget   explicitEmbeddedInverse;
	jadeMethodDefinitions
		isActive(): Boolean condition;
		labelTwice(): StringUtf8;
	)
memberKeyDefinitions
	ContentByID completeDefinition
	(
		id;
	)
	Gadgets completeDefinition
	(
		label;
	)
	GadgetKeys completeDefinition
	(
		myWidget.id;
		label;
	)
inverseDefinitions
	contentByID of ModelController automatic peerOf myController of Widget manual;
	allGadgets of Widget automatic parentOf myWidget of Gadget manual;
	gadgetsByKey of Widget automatic peerOf myWidget of Gadget manual;
	allActive of Widget automatic parentOf myWidget of Gadget manual;
typeSources
	Widget (
	jadeMethodSources
frameworkNative
{
frameworkNative(path: String): String;

vars
	file : File;
	regexResult : JadeRegexResult;
	first, second : String;
	buf : Binary[8];

begin
	create regexResult transient;
	JadeRegex@split("alpha;beta",";",true,regexResult);
	first := regexResult.at(1).value;
	second := regexResult.at(2).value;
	create file transient;
	file.fileName := path;
	file.kind := File.Kind_Binary;
	file.mode := File.Mode_IO;
	file.open();
	buf := "";
	return first & "-" & second & "-" & file.readBinary(file.fileLength);
epilog
	delete file;
	delete regexResult;
end;
}
hoistedVars
{
hoistedVars(): String;

vars
	x : Integer;

begin
	x := 1;
	vars
		y : String;
	constants
		K = 5;
y := "a";
if x + K = 6 then
	return y & "ok";
endif;
return "no";
end;
}
regexGate
{
regexGate(code: String): String;

vars

begin
	if JadeRegex@isExactMatch(code, "[A-Z]{2}[0-9]{4}") then
		return "valid";
	endif;
	if JadeRegex@isMatch(code, "[0-9]") then
		return "partial";
	endif;
	return "invalid";
end;
}
init
{
init(setId: StringUtf8; setKind: StringUtf8; setScore: Integer) updating;

vars
	stamp: TimeStamp;

begin
	self.myController := ModelController.firstInstance;
	self.id := setId;
	self.kind := setKind;
	self.score := setScore + stamp.getSecondsFromUnixEpoch();
end;
}
describe
{
describe(): StringUtf8;

vars

begin
	if self.kind = self.KindA then
		return "kind a";
	elseif self.kind = self.KindB then
		return "kind b score=" & self.score;
	else
		return "kind other";
	endif;
end;
}
bump
{
bump(by: Integer) updating;

vars
	i: Integer;

begin
	i := 0;
	while i < 3 do
		self.score += by;
		i += 1;
	endwhile;
end;
}
restSemantics
{
restSemantics(): StringUtf8;

vars
	g : Gadget;
	gadgetSeq : Parts;

begin
	g := self.gadgetsByKey[ self.id, "bb" ];
	if g = null then
		return "nogadget";
	endif;
	if not g.isKindOf( Gadget ) then
		return "notkind";
	endif;
	if g.rank < 0 then
		return "neg";
	endif;
	create gadgetSeq transient;
	gadgetSeq.add( g );
	gadgetSeq.add( g );
	return gadgetSeq.size().String;
end;
}
gadgetCount
{
gadgetCount(): Integer;

vars
	g: Gadget;
	count: Integer;

begin
	foreach g in self.allGadgets do
		count += 1;
	endforeach;
	return count;
end;
}
countActive
{
countActive(): Integer;

vars
	g: Gadget;
	count: Integer;

begin
	foreach g in self.allActive do
		count += 1;
	endforeach;
	return count;
end;
}
labelCount
{
labelCount(lbl: StringUtf8): Integer;

vars
	g: Gadget;
	count: Integer;

begin
	foreach g in self.allGadgets where g.label = lbl do
		count += 1;
	endforeach;
	return count;
end;
}
toggleGadget
{
toggleGadget(g: Gadget): Boolean updating;

vars
	ret: Boolean;

begin
	if self.allGadgets.includes(g) then
		self.allGadgets.remove(g);
		ret := false;
	else
		self.allGadgets.add(g);
		ret := true;
	endif;
	return ret;
end;
}
gadgetByLabel
{
gadgetByLabel(lbl: StringUtf8): StringUtf8;

vars
	g: Gadget;

begin
	g := self.allGadgets[lbl];
	if g = null then
		return "none";
	endif;
	return g.labelTwice();
end;
}
switchKind
{
switchKind(): StringUtf8;

vars

begin
	switch self.kind do
		case (Widget.KindA):
			return "is A";
		case Widget.KindB:
			return "is B";
		default:
			return "is other";
	endswitch;
end;
}
rangeSum
{
rangeSum(): Integer;

vars
	i: Integer;
	sum: Integer;

begin
	foreach i in Widget.BandLow to Widget.BandHigh do
		sum += i;
	endforeach;
	return sum;
end;
}
addPart
{
addPart(g: Gadget) updating;

vars

begin
	if self.parts.size() >= 3 then
		FatalError.raise_(1, "too many parts");
	endif;
	self.parts.add(g);
end;
}
partCount
{
partCount(): Integer;

vars

begin
	return self.parts.size();
end;
}
firstPartLabel
{
firstPartLabel(): StringUtf8;

vars
	g: Gadget;

begin
	g := self.parts.first;
	if g = null then
		return "empty";
	endif;
	return g.labelTwice();
end;
}
partAt
{
partAt(i: Integer): StringUtf8;

vars
	g: Gadget;

begin
	g := self.parts[i];
	if g = null then
		return "none";
	endif;
	return g.label;
end;
}
hasPart
{
hasPart(g: Gadget): Boolean;

vars

begin
	return self.parts.includes(g);
end;
}
clearParts
{
clearParts() updating;

vars

begin
	self.parts.clear;
end;
}
classify
{
classify(n: Integer): StringUtf8;

vars

begin
	if n < 0 then
		return "neg";
	elseif n = 0 then
		return "zero";
	elseif n < 10 then
		return "small";
	elseif n < 100 then
		return "medium";
	else
		return "large";
	endif;
end;
}
countActiveParts
{
countActiveParts(): Integer;

vars
	g: Gadget;
	count: Integer;

begin
	foreach g in self.parts where g.active = true do
		count += 1;
	endforeach;
	return count;
end;
}
	)
	Gadget (
	jadeMethodSources
isActive
{
isActive(): Boolean condition;

vars

begin
	return self.active;
end;
}
labelTwice
{
labelTwice(): StringUtf8;

vars

begin
	return self.label & self.label;
end;
}
	)
