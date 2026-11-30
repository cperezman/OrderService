// Removes the records created by the sample events, so the simulation can be run again from scratch.
// Run: sf apex run --file scripts/apex/reset-demo.apex

Set<String> orderIds = new Set<String>{ 'ord_77d1e9', 'ord_52ab10' };

delete [SELECT Id FROM Order_Event__c WHERE Order_External_Id__c IN :orderIds OR Event_Id__c IN ('evt_001', 'evt_002', 'evt_003', 'evt_004')];
delete [SELECT Id FROM Order__c WHERE External_Id__c IN :orderIds]; // order lines are deleted with their order
delete [SELECT Id FROM Account WHERE External_Id__c = 'acct_8f3c2a'];

System.debug(LoggingLevel.ERROR, 'Demo data removed.');
