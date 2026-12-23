# Add Wax to an Xcode project by hand

In Xcode: File > Add Package Dependencies, `https://github.com/christopherkarani/Wax.git`, then
add `Wax` and `WaxUI` to the app target.

Without Xcode, edit `<App>.xcodeproj/project.pbxproj`. All seven edits are needed. The IDs below
are examples: any 24 hexadecimal digits that the file doesn't use yet.

1. In the `PBXBuildFile` section. If there is none, add it as the first section in `objects`:

```
/* Begin PBXBuildFile section */
		57A800000000000000000004 /* Wax in Frameworks */ = {isa = PBXBuildFile; productRef = 57A800000000000000000002 /* Wax */; };
		57A800000000000000000005 /* WaxUI in Frameworks */ = {isa = PBXBuildFile; productRef = 57A800000000000000000003 /* WaxUI */; };
/* End PBXBuildFile section */
```

2. In `files` of the app target's `PBXFrameworksBuildPhase`. If the target has no such phase,
   add one and list it in the target's `buildPhases`:

```
				57A800000000000000000004 /* Wax in Frameworks */,
				57A800000000000000000005 /* WaxUI in Frameworks */,
```

3. In the app's `PBXNativeTarget`, in `packageProductDependencies`. Add the list if it isn't there:

```
			packageProductDependencies = (
				57A800000000000000000002 /* Wax */,
				57A800000000000000000003 /* WaxUI */,
			);
```

4. In the `PBXProject` object, in `packageReferences`. Add the list if it isn't there:

```
			packageReferences = (
				57A800000000000000000001 /* XCRemoteSwiftPackageReference "Wax" */,
			);
```

5. At the end of `objects`, after the last section:

```
/* Begin XCRemoteSwiftPackageReference section */
		57A800000000000000000001 /* XCRemoteSwiftPackageReference "Wax" */ = {
			isa = XCRemoteSwiftPackageReference;
			repositoryURL = "https://github.com/christopherkarani/Wax.git";
			requirement = {
				kind = upToNextMinorVersion;
				minimumVersion = 0.1.55;
			};
		};
/* End XCRemoteSwiftPackageReference section */
```

6. Then the products:

```
/* Begin XCSwiftPackageProductDependency section */
		57A800000000000000000002 /* Wax */ = {
			isa = XCSwiftPackageProductDependency;
			package = 57A800000000000000000001 /* XCRemoteSwiftPackageReference "Wax" */;
			productName = Wax;
		};
		57A800000000000000000003 /* WaxUI */ = {
			isa = XCSwiftPackageProductDependency;
			package = 57A800000000000000000001 /* XCRemoteSwiftPackageReference "Wax" */;
			productName = WaxUI;
		};
/* End XCSwiftPackageProductDependency section */
```

7. New Swift files. When the target has `fileSystemSynchronizedGroups`, Xcode compiles every file
   in the app's folder and nothing more is needed. Otherwise add each file to a `PBXGroup`, as a
   `PBXFileReference`, and to the target's `PBXSourcesBuildPhase`, as a `PBXBuildFile`.

Leave `Package.resolved` alone; Xcode writes it on the first build. If a section already exists,
add your lines to it instead of writing a second one.
