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
membershipDefinitions
	ContentByID of Widget;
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
		KindA:                         StringUtf8 = "a";
		KindB:                         StringUtf8 = "b";
	attributeDefinitions
		id:                            StringUtf8[30];
		kind:                          StringUtf8[30];
		score:                         Integer;
	referenceDefinitions
		myController:                  ModelController   explicitEmbeddedInverse, protected;
	jadeMethodDefinitions
		init(
			setId: StringUtf8;
			setKind: StringUtf8;
			setScore: Integer) updating;
		describe(): StringUtf8;
		bump(
			by: Integer) updating;
	)
	Gadget completeDefinition
	(
	attributeDefinitions
		label:                         StringUtf8;
	jadeMethodDefinitions
		labelTwice(): StringUtf8;
	)
memberKeyDefinitions
	ContentByID completeDefinition
	(
		id;
	)
inverseDefinitions
	contentByID of ModelController automatic peerOf myController of Widget manual;
typeSources
	Widget (
	jadeMethodSources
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
	)
	Gadget (
	jadeMethodSources
labelTwice
{
labelTwice(): StringUtf8;

vars

begin
	return self.label & self.label;
end;
}
	)
