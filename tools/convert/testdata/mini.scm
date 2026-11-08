jadeVersionNumber "25.0.01";
schemaDefinition
MiniSchema subschemaOf RootSchema completeDefinition;
importedPackageDefinitions
	JadeOrbPackage is JadeOrbSchema::JadeOrbPackage
	(
	importedClassDefinitions
		Orb
	importedInterfaceDefinitions
		IOrbRoute
		IOrbTemplate
	)
localeDefinitions
	5129 "English (New Zealand)" schemaDefaultLocale;
typeHeaders
	MiniSchema subclassOf RootSchemaApp transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
	Controllers subclassOf Object;
	ModelController subclassOf Controllers;
	ViewController subclassOf Controllers;
	GMiniSchema subclassOf RootSchemaGlobal transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
	Items subclassOf Object;
	Activity subclassOf Items;
	Content subclassOf Items;
	ContentState subclassOf Items;
	User subclassOf Items;
	ItemsTransient subclassOf Object transient;
	Error subclassOf ItemsTransient transient;
	Routes subclassOf Object;
	RouteHome subclassOf Routes;
	RouteUser subclassOf Routes;
	SMiniSchema subclassOf RootSchemaSession transient, sharedTransientAllowed, transientAllowed, subclassSharedTransientAllowed, subclassTransientAllowed;
	ActivityByTimeAdded subclassOf DynaDictionary loadFactor = 66;
	ContentByRating subclassOf DynaDictionary loadFactor = 66;
	ActivityByUser subclassOf MemberKeyDictionary duplicatesAllowed, loadFactor = 66;
	ContentByID subclassOf MemberKeyDictionary loadFactor = 66;
	ContentStateByContent subclassOf MemberKeyDictionary loadFactor = 66;
	ContentStateByContentAndUser subclassOf MemberKeyDictionary loadFactor = 66;
	UserByUsername subclassOf MemberKeyDictionary loadFactor = 66;
membershipDefinitions
	ActivityByTimeAdded of Object;
	ContentByRating of Object;
	ActivityByUser of Activity;
	ContentByID of Content;
	ContentStateByContent of ContentState;
	ContentStateByContentAndUser of ContentState;
	UserByUsername of User;
typeDefinitions
	JadeOrbPackage::Orb completeDefinition
	(
	)
	Object completeDefinition
	(
	)
	RootSchemaApp completeDefinition
	(
	)
	MiniSchema completeDefinition
	(
	referenceDefinitions
		controllerView:                ViewController ;
	jadeMethodDefinitions
		init();
	)
	Controllers completeDefinition
	(
	)
	ModelController completeDefinition
	(
	referenceDefinitions
		activityByUser:                ActivityByUser   explicitInverse;
		contentByID:                   ContentByID   explicitInverse;
		userByUsername:                UserByUsername   explicitInverse;
	)
	ViewController completeDefinition
	(
	attributeDefinitions
		username:                      StringUtf8[64];
		view:                          Binary;
	jadeMethodDefinitions
		full(): Binary updating;
	implementInterfaces
		JadeOrbPackage::IOrbTemplate
		(
		full is full;
		)
	)
	RootSchemaGlobal completeDefinition
	(
	)
	GMiniSchema completeDefinition
	(
	)
	Items completeDefinition
	(
	)
	Activity completeDefinition
	(
	constantDefinitions
		TypePost:                      StringUtf8 = "post";
	attributeDefinitions
		message:                       StringUtf8 protected;
		progressEpisode:               Integer protected;
		timestamp:                     Integer64;
		type:                          StringUtf8[30] protected;
	referenceDefinitions
		myContent:                     Content ;
		myController:                  ModelController   explicitEmbeddedInverse, protected;
		myUser:                        User ;
	jadeMethodDefinitions
		create(
			setUser: User;
			setContent: Content) updating;
		getContentID(): StringUtf8;
	)
	Content completeDefinition
	(
	constantDefinitions
		TypeMovie:                     StringUtf8 = "Movie";
	attributeDefinitions
		addedOn:                       Date;
		cover:                         Binary;
		description:                   StringUtf8;
		id:                            StringUtf8[36];
		opensAt:                       Time;
		rating:                        Decimal[3,1] readonly;
		seenAt:                        TimeStamp;
		timeAdded:                     Integer64;
		title:                         StringUtf8;
		weight:                        Decimal[5,2];
	referenceDefinitions
		allMyContentState:             ContentStateByContentAndUser   explicitInverse, protected;
		myController:                  ModelController   explicitEmbeddedInverse, protected;
	jadeMethodDefinitions
		getRating(): StringUtf8;
		rating(
			set: Boolean;
			_value: Decimal io) mapping;
	)
	ContentState completeDefinition
	(
	constantDefinitions
		StatusFinished:                StringUtf8 = "Finished";
		StatusWatching:                StringUtf8 = "Watching";
	attributeDefinitions
		notes:                         StringUtf8;
		progress:                      Integer;
		rating:                        Integer;
		status:                        StringUtf8[30];
	referenceDefinitions
		myContent:                     Content   explicitEmbeddedInverse;
		myController:                  ModelController  protected;
		myUser:                        User   explicitEmbeddedInverse;
	jadeMethodDefinitions
		isWatching(): Boolean condition;
		update(
			setProgressNumber: Integer;
			setRating: Integer;
			setNotes: StringUtf8) updating;
	)
	User completeDefinition
	(
	attributeDefinitions
		password:                      StringUtf8;
	documentationText
`Stored in plain text, very insecure.`
		username:                      StringUtf8[64];
	referenceDefinitions
		allContentState:               ContentStateByContent   explicitInverse;
		allWatching:                   ContentStateByContent  where ContentState::isWatching explicitInverse;
		myController:                  ModelController   explicitEmbeddedInverse, protected;
	jadeMethodDefinitions
		create(
			setUsername: StringUtf8;
			setPassword: StringUtf8) updating;
	)
	ItemsTransient completeDefinition
	(
	)
	Error completeDefinition
	(
	attributeDefinitions
		id:                            StringUtf8;
		message:                       StringUtf8;
	jadeMethodDefinitions
		create(
			setID: StringUtf8;
			setMessage: StringUtf8) updating;
	)
	Routes completeDefinition
	(
	jadeMethodDefinitions
		execute(): Integer updating;
		render(executeResult: Integer): Binary updating;
	)
	RouteHome completeDefinition
	(
	referenceDefinitions
		activityByTimeAdded:           ActivityByTimeAdded ;
		contentByRating:               ContentByRating ;
	jadeMethodDefinitions
		render(executeResult: Integer): Binary updating;
	)
	RouteUser completeDefinition
	(
	attributeDefinitions
		username:                      StringUtf8;
	jadeMethodDefinitions
		render(executeResult: Integer): Binary updating;
	)
	RootSchemaSession completeDefinition
	(
	)
	SMiniSchema completeDefinition
	(
	)
	Collection completeDefinition
	(
	)
	Dictionary completeDefinition
	(
	)
	DynaDictionary completeDefinition
	(
	)
	ActivityByTimeAdded completeDefinition
	(
	jadeMethodDefinitions
		create() updating, lockReceiver;
	)
	ContentByRating completeDefinition
	(
	)
	MemberKeyDictionary completeDefinition
	(
	)
	ActivityByUser completeDefinition
	(
	)
	ContentByID completeDefinition
	(
	)
	ContentStateByContent completeDefinition
	(
	)
	ContentStateByContentAndUser completeDefinition
	(
	)
	UserByUsername completeDefinition
	(
	)
memberKeyDefinitions
	ActivityByUser completeDefinition
	(
		myUser;
	)
	ContentByID completeDefinition
	(
		id;
	)
	ContentStateByContent completeDefinition
	(
		myContent;
	)
	ContentStateByContentAndUser completeDefinition
	(
		myContent;
		myUser;
	)
	UserByUsername completeDefinition
	(
		username;
	)
inverseDefinitions
	activityByUser of ModelController automatic peerOf myController of Activity manual;
	contentByID of ModelController automatic peerOf myController of Content manual;
	userByUsername of ModelController automatic peerOf myController of User manual;
	allMyContentState of Content automatic parentOf myContent of ContentState manual;
	allContentState of User automatic parentOf myUser of ContentState manual;
	allWatching of User automatic parentOf myUser of ContentState manual;
databaseDefinitions
	MiniSchemaDb
	(
	databaseFileDefinitions
		"minischema";
	defaultFileDefinition "minischema";
	classMapDefinitions
		Activity in "minischema";
	)
typeSources
	MiniSchema (
	jadeMethodSources
init
{
init();

constants
	Root = "C:/Projects/Mini";

vars
	modelController: ModelController;

begin
	if ModelController.instances.size = 0 then
		beginTransaction;
		modelController := create ModelController persistent;
		commitTransaction;
	endif;

	Orb@init(appContext);
	Orb@addView("/", LoginViewRoute);
	Orb@addRoute("POST", "/content-submit", ContentSubmitRoute);
	Orb@addVirtualDirectory("/assets", Root & "/assets", 3600);
	Orb@addHtmlTemplate("base", Root & "/base.html");
	Orb@addStylesheet("main", Root & "/main.css");
	Orb@addView("/", RouteHome);
	Orb@addViewWithParameters("/user", RouteUser, "username");
	Orb@addRoute("GET", "/watching", RouteHome);
	Orb@addLiveRoute("/activity", ModelController.firstInstance.activityByUser, "homeActivity", null, null);
end;
}
	)
	RouteHome (
	jadeMethodSources
render
{
render(executeResult: Integer): Binary;
}
	)
	ContentState (
	jadeMethodSources
toggleWatching
{
toggleWatching(user : User) : Boolean updating;

vars
	ret : Boolean;

begin
	beginTransaction;
	if user.allContentState.includes(self) then
		user.allContentState.remove(self);
		ret := false;
	else
		user.allContentState.add(self);
		ret := true;
	endif;
	commitTransaction;

	return ret;
epilog
end;
}
	)
	ActivityByTimeAdded (
	jadeMethodSources
create
{
create() lockReceiver, updating;

vars

begin
	self.setMembership(Activity);
	self.addMemberKey("timeAdded", true, false);
	self.endKeys(true);

end;
}
	)
	ContentByRating (
	jadeMethodSources
create
{
create() lockReceiver, updating;

vars

begin
	self.setMembership(Content);
	self.addMemberKey("rating", true, false);
	self.endKeys(true);

end;
}
	)
